// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

import { SafeCast } from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import { ITIP20 } from "tempo-std/interfaces/ITIP20.sol";

import { IActionAdmission, IActionPortal, IZoneAction } from "../../interfaces/zone/IZoneAction.sol";
import { WithdrawalReceiver } from "./WithdrawalReceiver.sol";

/// @notice A single-input action returning one asset or unused input, only to the original wallet.
/// @dev Requires the proposed action-capable Portal. No legacy or caller-chosen return path.
abstract contract ZoneAction is WithdrawalReceiver, IZoneAction {
    using SafeCast for uint256;

    address public immutable outputToken;
    IActionAdmission public immutable admission;

    error NotAction();
    error NotAdmitted();
    error InvalidReturn();

    constructor(
        address input,
        // The base validates every input and output as a native TIP-20, excluding zero.
        // forge-lint: disable-next-line(missing-zero-check)
        address output,
        IActionAdmission admission_,
        address intermediate,
        address[] memory payouts
    ) WithdrawalReceiver(input, _assets(input, output, intermediate), payouts) {
        outputToken = output;
        admission = admission_;
    }

    function _assets(address input, address output, address intermediate)
        private
        pure
        returns (address[] memory assets)
    {
        bool via = intermediate != address(0);
        uint256 count = input == output ? 0 : 1;
        assets = new address[](via ? count + 1 : count);
        if (count != 0) assets[0] = output;
        if (via) assets[count] = intermediate;
    }

    /// @dev Check the application's argument length and economic effect, and clear every app allowance.
    ///      The Portal, input, return asset, consent checks and final balance checks are outside this hook.
    /// @return gross Expected result before the Portal fee, or the unused input on same-token routes.
    /// @return minNet Minimum credit after that fee.
    function _execute(uint128 amount, bytes32 ref, bytes calldata args)
        internal
        virtual
        returns (uint256 gross, uint128 minNet);

    function _receive(address portal, uint128 amount, bytes calldata data) internal override {
        uint64 org = _actionOrg(portal);
        Terms memory terms = abi.decode(data[:128], (Terms));
        // Expiry is intentionally a bound on the L1 execution block, not the private request time.
        // forge-lint: disable-next-line(block-timestamp)
        if (block.timestamp > terms.deadline || terms.ref == 0) revert InvalidTerms();
        if (address(admission) == address(0)) {
            if (terms.admission != 0) revert NotAdmitted();
        } else if (org == 0 || terms.admission == 0 || admission.active(address(this), portal, org) != terms.admission)
        {
            revert NotAdmitted();
        }

        bool change = outputToken == inputToken;
        uint256 baseline = _balance(outputToken) - (change ? amount : 0);
        (uint256 result, uint128 minNet) = _execute(amount, terms.ref, data[128:]);
        uint128 gross = result.toUint128();
        if (change ? gross >= amount : gross == 0) revert InvalidReturn();
        uint128 spent = change ? amount - gross : amount;
        _checkBalance(outputToken, baseline + gross);
        uint128 fee;
        bytes32 hash;
        if (gross != 0) {
            IActionPortal source = IActionPortal(portal);
            fee = source.calculateDepositFee();
            if (
                fee > terms.maxReturnFee || gross <= fee || gross - fee < minNet
                    || gross - fee < source.calculateBouncebackFee()
            ) revert InvalidReturn();

            uint256 escrow = ITIP20(outputToken).balanceOf(portal);
            _approve(outputToken, portal, gross);
            hash = _returnToZone(portal, gross);
            _checkSpent(outputToken, portal);
            if (hash == 0 || ITIP20(outputToken).balanceOf(portal) != escrow + gross - fee) revert InvalidReturn();
            if (!change) _checkBalance(outputToken, baseline);
        } else if (minNet != 0 || IActionPortal(portal).isAccessEnforced()) {
            revert InvalidReturn();
        }
        emit ActionSettled(
            portal, terms.ref, inputToken, amount, spent, gross == 0 ? address(0) : outputToken, gross, fee, hash
        );
    }

    /// @dev Only the localnet test fixtures substitute these two protocol operations.
    function _actionOrg(address portal) internal view virtual returns (uint64) {
        IActionPortal source = IActionPortal(portal);
        if (!source.actionActive()) revert NotAction();
        return source.callbackSenderOrg();
    }

    function _returnToZone(address portal, uint128 gross) internal virtual returns (bytes32) {
        return IActionPortal(portal).returnToZone(outputToken, gross);
    }
}
