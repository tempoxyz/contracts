// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

import { EncryptedDepositPayload, IWithdrawalReceiver } from "../external/tempo/IZone.sol";

/// @notice The part of a route shared by all products. A route is one direction, not an account.
struct Route {
    address portal;
    uint64 org;
    address input;
    address output;
    address recovery; // L1 recipient of a failed return deposit. Never supplied by the withdrawal.
    address checker; // Zero only if the product permits arbitrary encrypted recipients.
    uint128 maxInput;
}

/// @notice Callback data is abi.encode(Order). The withdrawal itself supplies the amount and token.
/// @dev quote is the minimum vault assets for Earn, the exact payment for cards and zero for swaps.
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

/// @notice Optional confirmation is for one actual withdrawal, not a reusable signature over a recipient.
/// @dev The checker must independently verify the signed request, payer, fallback and ciphertext.
interface IZoneEndpoint is IWithdrawalReceiver {
    event Configured(bytes32 indexed id, address indexed portal, uint64 indexed org);
    event Disabled(bytes32 indexed id);
    event Confirmed(bytes32 indexed id, bytes32 indexed digest);

    function route(bytes32 id) external view returns (Route memory);
    function disabled(bytes32 id) external view returns (bool);
    function disable(bytes32 id) external;
    /// @param callbackHash Hash the entire ABI-encoded Messenger call including its selector, not just the order.
    function digestFor(bytes32 callbackHash) external view returns (bytes32);
    function confirm(bytes32 id, bytes32 digest) external;
}
