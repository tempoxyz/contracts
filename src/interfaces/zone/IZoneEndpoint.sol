// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

import { EncryptedDepositPayload, IWithdrawalReceiver } from "../external/tempo/IZone.sol";

/// @notice The part of a route shared by all products. A route is one direction, not an account.
/// @dev The checker is not a route term. It belongs to the return path (Portal and output token).
struct Route {
    address portal;
    uint64 org;
    address input;
    address output;
    address recovery; // L1 recipient of a failed return deposit. Never supplied by the withdrawal.
    uint128 maxInput;
}

/// @notice What one withdrawal asks a route to do. Callback data is abi.encode(Instruction, signature).
/// @dev The withdrawal supplies the input token and amount. minNet and feeCap are in the return token
///      (the input token for card change). payment is the exact card payment and zero for Earn.
struct Instruction {
    bytes32 route;
    bytes32 ref;
    uint64 expiry;
    uint128 minNet;
    uint128 feeCap;
    uint128 payment;
    uint256 keyIndex;
    EncryptedDepositPayload encrypted;
}

/// @notice Every callback carries the return path's checker signature over the instruction and input amount.
/// @dev The checker signs before the withdrawal, after verifying the holder, org and encrypted recipient.
interface IZoneEndpoint is IWithdrawalReceiver {
    event Configured(bytes32 indexed id, address indexed portal, uint64 indexed org);
    event Disabled(bytes32 indexed id);
    event CheckerSet(address indexed portal, address indexed token, address checker);
    event PendingOperatorSet(address indexed pendingOperator);
    event OperatorTransferred(address indexed previous, address indexed operator);
    /// @notice One per successful callback. Join the deposit hash to the Portal's deposit or bounce to
    ///         reconcile private credit or the route's recovery.
    event Settled(
        bytes32 indexed id, bytes32 indexed ref, bytes32 indexed zoneDepositHash, uint256 input, uint256 output
    );

    function route(bytes32 id) external view returns (Route memory);
    function checker(address portal, address token) external view returns (address);
    function disabled(bytes32 id) external view returns (bool);
    /// @notice Whether a reference was used on this route's scope: the route itself, or for cards the program.
    function isSettled(bytes32 route, bytes32 ref) external view returns (bool);
    function disable(bytes32 id) external;
    function setChecker(address portal, address token, address checker) external;
    /// @notice The hash the checker signs: raw ECDSA for an EOA, or ERC-1271 for a contract.
    function instructionDigest(Instruction memory i, uint128 amount) external view returns (bytes32);
}
