// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

import { IZonePortalFees } from "./IZonePortalFees.sol";

/// @notice Proposed Zone entry, not a selector on the current Outbox. The signer is the only return and bounce
///         recipient. Zero return token means no return, not an arbitrary token.
interface IActionOutbox {
    function requestAction(
        address input,
        address receiver,
        uint128 amount,
        uint64 gasLimit,
        address returnToken,
        bool revealOrg,
        bytes calldata data
    ) external;
}

/// @notice Required Portal profile. Only the current receiver of a proved action can observe an active context.
///         The Portal must enforce the declared output, one return to the original nonce (or none for zero),
///         and reject ordinary deposits in the frame. An ordinary withdrawal is never an action.
interface IActionPortal is IZonePortalFees {
    function actionActive() external view returns (bool);
    function callbackSenderOrg() external view returns (uint64);
    function isAccessEnforced() external view returns (bool);
    function returnToZone(address token, uint128 amount) external returns (bytes32 queueHash);
}

/// @notice An optional product's permission for this source, not consent to a wallet debit.
interface IActionAdmission {
    function active(address receiver, address portal, uint64 org) external view returns (bytes32);
}

/// @notice A receiver always consumes one immutable asset.
interface IActionInput {
    function inputToken() external view returns (address);
}

/// @notice Reference profile for single-input actions. The wire standard remains IWithdrawalReceiver.
interface IZoneAction is IActionInput {
    /// @dev The four static words before the application's arguments. Use zero admission for an open action.
    struct Terms {
        bytes32 admission;
        uint64 deadline;
        uint128 maxReturnFee;
        bytes32 ref;
    }

    /// @notice One L1 execution, not proof of private credit. A reference is public, not a replay guard.
    event ActionSettled(
        address indexed portal,
        bytes32 indexed ref,
        address indexed input,
        uint128 amount,
        uint128 spent,
        address output,
        uint128 gross,
        uint128 fee,
        bytes32 queueHash
    );

    /// @notice The result or change asset. The request declares zero instead for an exact payment.
    function outputToken() external view returns (address);
    function admission() external view returns (IActionAdmission);
}
