// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { IExactInputMarket } from "../../../src/zone/endpoints/SwapEndpoint.sol";

/// @dev Test inventory, not a broker. Ten units of cash buy one unit of the second token.
contract InventoryMarket is IExactInputMarket {
    address public immutable cash;
    address public immutable unit;

    address public immutable endpoint;

    constructor(address endpoint_, address cash_, address unit_) {
        endpoint = endpoint_;
        cash = cash_;
        unit = unit_;
    }

    function exactInputPrepaid(address input, address output, uint128 amount, uint128 minimum, bytes32)
        external
        returns (uint128 out)
    {
        require(msg.sender == endpoint);
        if (input == cash && output == unit) out = amount / 10;
        else if (input == unit && output == cash) out = amount * 10;
        else revert();
        require(out >= minimum);
        require(IERC20(output).transfer(msg.sender, out));
    }
}
