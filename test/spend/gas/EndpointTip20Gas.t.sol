// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

import { ITIP20, ITIP20Token } from "tempo-std/interfaces/ITIP20.sol";

import { ZONE_MESSENGER_ADDRESS } from "../../../src/interfaces/external/tempo/IZone.sol";
import { IPropAMMVenue } from "../../../src/interfaces/external/propamm/IPropAMMVenue.sol";
import { Instruction } from "../../../src/interfaces/endpoints/IZoneEndpoint.sol";
import { ZoneEndpoint } from "../../../src/endpoints/ZoneEndpoint.sol";
import { DirectPoolFixture } from "../../endpoints/DirectPoolFixture.sol";

/// @notice Shared Zone endpoint callbacks on real TIP-20: the receiver call alone, which a withdrawal's `gasLimit`
///         must cover. The vault, Bridge program and DirectPropAMM pool are real. The Portal side is the endpoint
///         suites' double, so its costs only approximate a live Portal's.
/// @dev The second of two callbacks per flow, measured with `gasleft`, on endpoints seeded with one unit of each token as
///      the deployment runbook does. A repeat keeps its balance slots and standing allowance units, and still
///      creates its reference slot (about 250k). An unseeded endpoint creates each emptied balance slot again,
///      and a first payment to an empty settlement account creates one more (about 250k each).
contract EndpointTip20GasTest is DirectPoolFixture {
    function setUp() public override {
        super.setUp();
        ITIP20Token[3] memory tokens = [usd, unit, earnShare];
        address[2] memory endpoints = [address(earn), address(cards)];
        for (uint256 e; e < endpoints.length; ++e) {
            for (uint256 t; t < tokens.length; ++t) {
                if (tokens[t] == earnShare) {
                    vm.prank(address(second));
                    require(earnShare.transfer(address(this), 1));
                } else {
                    tokens[t].mint(address(this), 1);
                }
                tokens[t].approve(endpoints[e], 1);
                ZoneEndpoint(endpoints[e]).seed(address(tokens[t]));
            }
        }
    }

    function test_gasEndpointCardStable() public {
        _measure("card.stable", address(cards), address(usd), stable, PAYMENT, 550_000);
    }

    function test_gasEndpointCardEarn() public {
        _measure("card.earn", address(cards), address(earnShare), shares, PAYMENT, 950_000);
    }

    function test_gasEndpointCardConverted() public {
        bytes32 id = _convertedProgram(_directPool(), 0);
        _measure("card.converted", address(cards), address(earnShare), id, PAYMENT, 750_000);
    }

    function test_gasEndpointDeposit() public {
        _measure("deposit", address(earn), address(usd), entry, 0, 850_000);
    }

    function test_gasEndpointDepositConverted() public {
        IPropAMMVenue pool = _directPool();
        _measure("deposit.converted", address(earn), address(unit), _convertedPosition(pool, true, 0), 0, 950_000);
    }

    function test_gasEndpointRedeem() public {
        _measure("redeem", address(earn), address(earnShare), exit, 0, 600_000);
    }

    function test_gasEndpointRedeemConverted() public {
        IPropAMMVenue pool = _directPool();
        _measure("redeem.converted", address(earn), address(earnShare), _convertedPosition(pool, false, 0), 0, 650_000);
    }

    function _measure(string memory name, address endpoint, address token, bytes32 id, uint128 payment, uint256 limit)
        private
    {
        _callback(endpoint, token, id, payment, "1");
        uint256 used = _callback(endpoint, token, id, payment, "2");
        vm.snapshotValue("endpoint-tip20", name, used);
        // A little above today's cost, so a change that needs a larger gasLimit has to say so here.
        assertLe(used, limit);
    }

    function _callback(address endpoint, address token, bytes32 id, uint128 payment, bytes32 ref)
        private
        returns (uint256 used)
    {
        Instruction memory ins = _instruction(id, payment);
        ins.ref = ref;
        bytes memory data = _data(ins);
        first.openFrame(endpoint, ORG, 0);
        vm.prank(address(first));
        require(ITIP20(token).transfer(ZONE_MESSENGER_ADDRESS, AMOUNT));
        vm.startPrank(ZONE_MESSENGER_ADDRESS);
        require(ITIP20(token).transfer(endpoint, AMOUNT));
        uint256 before = gasleft();
        ZoneEndpoint(endpoint).onWithdrawalReceived(1, address(first), TAG, token, AMOUNT, data);
        used = before - gasleft();
        vm.stopPrank();
        first.closeFrame();
    }
}
