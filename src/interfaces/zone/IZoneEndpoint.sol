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

/// @notice Callback data is abi.encode(Order, signature). The withdrawal itself supplies the amount and token.
/// @dev quote is the minimum vault assets for an Earn redemption, the exact payment for cards, otherwise zero.
///      minNet and feeCap are in the return token (the input token for card change).
struct Order {
    bytes32 id;
    bytes32 ref;
    uint64 expiry;
    uint128 minNet;
    uint128 feeCap;
    uint128 quote;
    uint256 keyIndex;
    EncryptedDepositPayload encrypted;
}

/// @notice Every callback carries the return path's checker signature over the order and input amount.
/// @dev The checker signs before the withdrawal, after verifying the holder, org and encrypted recipient.
interface IZoneEndpoint is IWithdrawalReceiver {
    event Configured(bytes32 indexed id, address indexed portal, uint64 indexed org);
    event Disabled(bytes32 indexed id);
    event CheckerSet(address indexed portal, address indexed token, address checker);
    event PendingOperatorSet(address indexed pendingOperator);
    event OperatorTransferred(address indexed previous, address indexed operator);
    /// @notice One per successful callback. A zero deposit hash means no return. Join a nonzero hash
    ///         to the Portal's deposit or bounce to reconcile private credit or the route's recovery.
    event Settled(
        bytes32 indexed id, bytes32 indexed ref, bytes32 indexed zoneDepositHash, uint256 input, uint256 output
    );

    function route(bytes32 id) external view returns (Route memory);
    function checker(address portal, address token) external view returns (address);
    function disabled(bytes32 id) external view returns (bool);
    function disable(bytes32 id) external;
    function setChecker(address portal, address token, address checker) external;
    /// @notice The hash the checker signs: raw ECDSA for an EOA, or ERC-1271 for a contract.
    function orderDigest(Order memory o, uint128 amount) external view returns (bytes32);
}
