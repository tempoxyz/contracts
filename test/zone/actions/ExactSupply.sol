// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

import { IERC4626 } from "@openzeppelin/contracts/interfaces/IERC4626.sol";
import { IActionPortal } from "../../../src/interfaces/zone/IZoneAction.sol";
import { WithdrawalReceiver } from "../../../src/zone/actions/WithdrawalReceiver.sol";

/// @notice Example independent integration: supply an exact amount to a public ERC-4626 market.
/// @dev Ordinary withdrawal on open Portals only. The public beneficiary can be anyone; this is NOT a
///      self-only or delegated deposit. There is no return and no dependency on Earn, an installer or a signer.
contract ExactSupply is WithdrawalReceiver {
    IERC4626 public immutable market;

    constructor(IERC4626 market_) WithdrawalReceiver(market_.asset(), new address[](0), new address[](0)) {
        market = market_;
    }

    function _receive(address portal, uint128 amount, bytes calldata data) internal override {
        if (IActionPortal(portal).isAccessEnforced() || data.length != 96) revert InvalidTerms();
        (address beneficiary, uint128 minShares, uint64 deadline) = abi.decode(data, (address, uint128, uint64));
        if (beneficiary == address(0) || beneficiary == address(this) || minShares == 0 || block.timestamp > deadline) {
            revert InvalidTerms();
        }
        uint256 before = market.balanceOf(beneficiary);
        _approve(inputToken, address(market), amount);
        uint256 minted = market.deposit(amount, beneficiary);
        _checkSpent(inputToken, address(market));
        if (minted < minShares || market.balanceOf(beneficiary) != before + minted) revert UnexpectedBalance();
    }
}
