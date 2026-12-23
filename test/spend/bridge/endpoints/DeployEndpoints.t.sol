// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

import { DeployEndpointsScript } from "../../../../script/zone/deploy/DeployEndpoints.s.sol";
import { IEarnVault } from "../../../../src/interfaces/earn/IEarnVault.sol";
import { IPropAMMVenue } from "../../../../src/interfaces/external/propamm/IPropAMMVenue.sol";
import { IBridgeSpenderFactory } from "../../../../src/spend/providers/bridge/interfaces/IBridgeSpenderFactory.sol";
import { EndpointFixture } from "./EndpointFixture.sol";

contract DeployEndpointsTest is EndpointFixture {
    uint256 internal constant DEPLOYER_PK = uint256(keccak256("tempo.endpoint.deployer"));
    string internal constant OUTPUT = "reports/test-deploy-endpoints.json";
    address internal multisig = makeAddr("multisig");
    DeployEndpointsScript internal script;

    function _setUpScript() internal {
        vm.setEnv("DEPLOYER_PRIVATE_KEY", vm.toString(DEPLOYER_PK));
        vm.createDir("reports", true);
        vm.writeFile(OUTPUT, '{"latestOutputs":{}}');
        script = new DeployEndpointsScript();
    }

    function test_deploysRegistersAndNominatesTheOperator() public {
        _setUpScript();
        DeployEndpointsScript.Output memory out = script.run(_input(IBridgeSpenderFactory(address(bridgeFactory))));
        address deployer = vm.addr(DEPLOYER_PK);
        assertEq(out.earnRoutes.length, 2);
        assertEq(out.cardRoutes.length, 1);
        assertEq(out.earn.route(out.earnRoutes[0]).input, address(usd));
        assertEq(out.earn.route(out.earnRoutes[1]).input, address(earnShare));
        assertEq(out.cards.route(out.cardRoutes[0]).portal, address(first));
        assertEq(out.earn.operator(), deployer);
        assertEq(out.earn.pendingOperator(), multisig);
        assertEq(out.cards.pendingOperator(), multisig);
        vm.prank(multisig);
        out.earn.acceptOperator();
        assertEq(out.earn.operator(), multisig);
        string memory json = vm.readFile(OUTPUT);
        assertEq(vm.parseJsonAddress(json, ".latestOutputs.zoneEarnEndpoint"), address(out.earn));
        assertEq(vm.parseJsonAddress(json, ".latestOutputs.zoneCardEndpoint"), address(out.cards));
        assertEq(vm.parseJsonBytes32Array(json, ".latestOutputs.zoneEarnEndpointRoutes")[1], out.earnRoutes[1]);
    }

    function test_earnOnlyWithoutASpenderFactory() public {
        _setUpScript();
        DeployEndpointsScript.Input memory input = _input(IBridgeSpenderFactory(address(0)));
        input.cards = new DeployEndpointsScript.CardRoute[](0);
        DeployEndpointsScript.Output memory out = script.run(input);
        assertEq(address(out.cards), address(0));
        assertEq(out.earn.pendingOperator(), multisig);
    }

    function test_refusesCardRoutesWithoutAFactoryAnotherChainOrNoOperator() public {
        _setUpScript();
        DeployEndpointsScript.Input memory input = _input(IBridgeSpenderFactory(address(0)));
        vm.expectRevert(DeployEndpointsScript.BindingFailed.selector);
        script.run(input);

        input = _input(IBridgeSpenderFactory(address(bridgeFactory)));
        input.expectedChainId = block.chainid + 1;
        vm.expectRevert(
            abi.encodeWithSelector(DeployEndpointsScript.UnexpectedChain.selector, block.chainid, block.chainid + 1)
        );
        script.run(input);

        input.expectedChainId = block.chainid;
        input.operator = address(0);
        vm.expectRevert(DeployEndpointsScript.NoOperator.selector);
        script.run(input);
    }

    function _input(IBridgeSpenderFactory factory) internal view returns (DeployEndpointsScript.Input memory input) {
        input.expectedChainId = block.chainid;
        input.operator = multisig;
        input.spenderFactory = factory;
        input.outputPath = OUTPUT;
        input.earn = new DeployEndpointsScript.EarnRoute[](2);
        input.earn[0] = DeployEndpointsScript.EarnRoute(
            _route(first, address(usd), address(earnShare)),
            IEarnVault(address(earnVault)),
            IPropAMMVenue(address(0)),
            0,
            true,
            0
        );
        input.earn[1] = DeployEndpointsScript.EarnRoute(
            _route(first, address(earnShare), address(usd)),
            IEarnVault(address(earnVault)),
            IPropAMMVenue(address(0)),
            0,
            false,
            0
        );
        input.cards = new DeployEndpointsScript.CardRoute[](1);
        input.cards[0] = DeployEndpointsScript.CardRoute(
            _route(first, address(usd), address(usd)),
            SPENDER_ID,
            settlement,
            address(usd),
            IEarnVault(address(0)),
            IPropAMMVenue(address(0)),
            0,
            0
        );
    }
}
