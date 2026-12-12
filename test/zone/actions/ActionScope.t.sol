// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

import { Test } from "forge-std/Test.sol";
import { ZONE_OUTBOX } from "tempo-zones/interfaces/IZone.sol";
import { IActionOutbox } from "../../../src/interfaces/zone/IZoneAction.sol";

/// @dev Executable specification for a future Zone policy, not a deployable Zone feature. The protocol, not
///      this predicate, must authenticate the grant, enforce expiry and meter gross debits against its limits.
contract ActionScope {
    struct Rule {
        address input;
        address receiver;
        address output;
        uint64 minGas;
        uint64 maxGas;
        uint128 maxGross;
        bool revealOrg;
    }

    error OutsideScope();

    function checkCall(
        address,
        address,
        bytes32,
        bytes calldata params,
        uint256 index,
        uint256 count,
        address target,
        uint256 value,
        bytes calldata input
    ) external pure returns (bytes4) {
        if (
            index != 0 || count != 1 || target != ZONE_OUTBOX || value != 0 || params.length > 1024
                || input.length > 4 + 8 * 32 + 1024 || bytes4(input[:4]) != IActionOutbox.requestAction.selector
        ) {
            revert OutsideScope();
        }
        (
            address token,
            address receiver,
            uint128 amount,
            uint64 gasLimit,
            address output,
            bool show,
            bytes memory data
        ) = abi.decode(input[4:], (address, address, uint128, uint64, address, bool, bytes));
        bytes memory canonical =
            abi.encodeCall(IActionOutbox.requestAction, (token, receiver, amount, gasLimit, output, show, data));
        if (amount == 0 || gasLimit == 0 || keccak256(input) != keccak256(canonical)) revert OutsideScope();
        Rule[] memory rules = abi.decode(params, (Rule[]));
        for (uint256 i; i < rules.length; ++i) {
            Rule memory r = rules[i];
            if (
                token == r.input && receiver == r.receiver && output == r.output && r.revealOrg == show
                    && amount <= r.maxGross && gasLimit >= r.minGas && gasLimit <= r.maxGas
            ) {
                return ActionScope.checkCall.selector;
            }
        }
        revert OutsideScope();
    }
}

contract ActionScopeTest is Test {
    ActionScope private scope;
    bytes private params;

    function setUp() public {
        scope = new ActionScope();
        ActionScope.Rule[] memory rules = new ActionScope.Rule[](4);
        for (uint160 i = 1; i <= 4; ++i) {
            rules[i - 1] = ActionScope.Rule(address(i), address(10 + i), address(i), 2_000_000, 3_000_000, 10e6, true);
        }
        params = abi.encode(rules);
        assertLe(params.length, 1024);
    }

    function _call(address receiver, uint128 amount, uint64 gasLimit, address output, bool reveal, uint256 length)
        private
        pure
        returns (bytes memory)
    {
        return abi.encodeCall(
            IActionOutbox.requestAction, (address(4), receiver, amount, gasLimit, output, reveal, new bytes(length))
        );
    }

    function _allowed(bytes memory data, uint256 count) private view returns (bool) {
        bytes memory args = abi.encodeCall(
            ActionScope.checkCall, (address(1), address(2), bytes32("grant"), params, 0, count, ZONE_OUTBOX, 0, data)
        );
        (bool ok, bytes memory result) = address(scope).staticcall{ gas: 50_000 }(args);
        return ok && keccak256(result) == keccak256(abi.encode(ActionScope.checkCall.selector));
    }

    function test_oneCanonicalCallEvenAtMaximumSize() public view {
        bytes memory good = _call(address(14), 10e6, 3_000_000, address(4), true, 192);
        assertTrue(_allowed(good, 1));
        assertTrue(_allowed(_call(address(14), 10e6, 2_000_000, address(4), true, 1024), 1));
        assertFalse(_allowed(good, 2));
        assertFalse(_allowed(bytes.concat(good, hex"00"), 1));
        assertFalse(_allowed(abi.encodeWithSignature("approve(address,uint256)", ZONE_OUTBOX, 10e6), 1));
        assertFalse(_allowed(_call(address(14), 10e6, 2_000_000, address(4), true, 1025), 1));
    }

    function test_individuallyAllowedFieldsDoNotCombine() public view {
        assertFalse(_allowed(_call(address(11), 10e6, 3_000_000, address(4), true, 192), 1));
        assertFalse(_allowed(_call(address(14), 10e6, 3_000_000, address(1), true, 192), 1));
        assertFalse(_allowed(_call(address(14), 10e6, 3_000_000, address(4), false, 192), 1));
        assertFalse(_allowed(_call(address(14), 10e6 + 1, 3_000_000, address(4), true, 192), 1));
        assertFalse(_allowed(_call(address(14), 10e6, 3_000_001, address(4), true, 192), 1));
        assertFalse(_allowed(_call(address(14), 10e6, 1_999_999, address(4), true, 192), 1));
    }
}
