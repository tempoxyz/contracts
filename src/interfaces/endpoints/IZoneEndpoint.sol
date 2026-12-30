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
}

/// @notice EarnEndpoint's terms. The route's side that is the vault's share sets the direction.
/// @dev pool is zero iff the route's cash side is already the vault asset; otherwise it converts at par.
struct EarnTerms {
    address vault;
    address pool;
}

/// @notice BridgeCardEndpoint's terms. destination is the program's settlement account.
/// @dev No vault: the input pays. A vault: shares withdraw exactly the payment in the vault asset. A vault and a
///      pool: that asset converts at par into the pool's other token, which pays.
struct CardTerms {
    bytes32 program;
    address destination;
    address vault;
    address pool;
}

/// @notice What one withdrawal asks a route to do. Callback data is abi.encode(Instruction).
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

/// @notice A shared withdrawal receiver. A route admits one Portal and disclosed org.
/// @dev Until a Portal's returns are activated (TIP-1167), the encrypted return recipient is not
///      authenticated: whoever signs the withdrawal, the account or a key it delegated to, can direct a
///      return or card change to any account whose org accepts deposits from this endpoint. A card
///      payment may be as small as one unit, so its change can be almost the whole input. See
///      docs/endpoints/design.md.
interface IZoneEndpoint is IWithdrawalReceiver {
    event Configured(bytes32 indexed id, address indexed portal, uint64 indexed org);
    event Unregistered(bytes32 indexed id);
    event PendingOperatorSet(address indexed pendingOperator);
    event OperatorTransferred(address indexed previous, address indexed operator);
    event ReturnsActivated(address indexed portal);
    /// @notice One per successful callback. Join the deposit hash to the Portal's deposit or bounce to
    ///         reconcile private credit or the route's recovery.
    event Settled(
        bytes32 indexed id, bytes32 indexed ref, bytes32 indexed zoneDepositHash, uint256 input, uint256 output
    );

    /// @notice Registers and unregisters routes and activates returns.
    function operator() external view returns (address);
    /// @notice The account that may take over with acceptOperator, or zero.
    function pendingOperator() external view returns (address);
    function route(bytes32 id) external view returns (Route memory);
    /// @notice The product terms a route was registered with, abi-encoded as the endpoint's terms struct
    ///         (EarnTerms or CardTerms). All zero for an unknown ID; route(id) tells.
    function terms(bytes32 id) external view returns (bytes memory);
    /// @notice Whether a reference was used on this route's scope: the route itself, or for cards the program.
    /// @dev Every route to one card program shares its references, whatever the org, Portal or funding.
    ///      True does not mean that this card route paid: Settled names the route that used the reference.
    ///      A card ID reads false while unregistered; its program's references stay used.
    function isSettled(bytes32 route, bytes32 ref) external view returns (bool);
    /// @notice Whether this Portal's returns use TIP-1167 returnToZone, which credits the withdrawal's
    ///         sender and ignores the encrypted recipient and recovery account.
    function returnsActive(address portal) external view returns (bool);
    /// @notice Adds a route under its ID: keccak256(abi.encode(chainid, endpoint, r, keccak256(terms))).
    ///         terms is abi.encode of the endpoint's terms struct, exactly. Reverts while the ID is registered.
    ///         Only the operator.
    function register(Route calldata r, bytes calldata terms) external returns (bytes32 id);
    /// @notice Stops queued and future callbacks on a route and deletes it. register with the same terms restores
    ///         the same ID. Only the operator.
    function unregister(bytes32 id) external;
    /// @notice Nominates the next operator, who takes over with acceptOperator.
    function transferOperator(address next) external;
    function acceptOperator() external;
    /// @notice The operator switches a Portal to returnToZone once it supports TIP-1167. One-way.
    function activateReturns(address portal) external;
    /// @notice Pulls one unit of a TIP-20 the endpoint holds none of from the caller, so callbacks reuse its
    ///         balance slot instead of creating it each time (about 250k gas). Anyone may call it. The unit stays.
    function seed(address token) external;
}
