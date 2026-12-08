// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

import { EncryptedDepositPayload } from "../external/tempo/IZone.sol";

/// @title IOrgRouter
/// @notice The org router core: one entry point for every Zone's withdrawal callbacks, scoped by the sender's
///         ZoneIdentity org. It authenticates the callback, checks the org's grant for the named module, hands the
///         module at most `maxInput`, and returns one token to the source Zone.
/// @dev Proposal in docs/zone/org-router.md; not implemented. The same interface serves design A (a contract at a
///      release address) and design B (a protocol predeploy at a fixed address), so modules and clients do not
///      change between them.
interface IOrgRouter {
    /// @notice The encrypted deposit back to the source Zone, with a cap on the Portal's deposit fee.
    struct Return {
        uint256 keyIndex;
        EncryptedDepositPayload encrypted;
        address refundRecipient;
        uint128 maxDepositFee;
    }

    /// @notice A callback's data: `abi.encode(Call)`, which must end the call's calldata.
    /// @dev `returnToken` is the module's output, or the withdrawn token when the module returns unused input.
    ///      The core returns its whole balance increase of `returnToken`, at least `minReturn`, in one deposit.
    struct Call {
        address module;
        uint128 maxInput;
        address returnToken;
        uint128 minReturn;
        bytes moduleData;
        Return zoneReturn;
    }

    /// @notice A module call settled. Carries no senderTag, Zone account or org.
    /// @dev Not proof of a Zone action alone: bind it to the source Portal's `WithdrawalProcessed` in the same transaction.
    event Executed(
        address indexed module,
        address indexed inputToken,
        address indexed returnToken,
        uint256 inputUsed,
        uint256 returned,
        bytes32 zoneDepositHash
    );
    event GrantUpdated(uint32 indexed zoneId, uint64 indexed orgId, address indexed module, bool allowed);

    error BadFlow();
    error DepositFeeTooHigh(uint128 fee);
    error InsufficientReturn();
    error InvalidMaxInput();
    error InvalidSourcePortal();
    error NoGrant();
    error NotPortalAdmin();
    error NotZoneMessenger();
    error NothingUsed();
    error OrgNotRevealed();
    error ReentrantCall();
    error ResidualBalance();

    /// @notice Grants or revokes org `orgId` of Zone `zoneId` the use of `module`.
    /// @dev Only the admin of `zoneId`'s Factory-registered Portal: a module call acts for the Zone's members.
    function setGrant(uint32 zoneId, uint64 orgId, address module, bool allowed) external;

    /// @notice Whether org `orgId` of Zone `zoneId` may call `module`.
    function grant(uint32 zoneId, uint64 orgId, address module) external view returns (bool);

    /// @notice Sets the standing approval of `token` to `zoneId`'s Portal that a return would set on first use.
    function warm(uint32 zoneId, address token) external;
}

/// @title IZoneModule
/// @notice What the core hands a callback's input to: an Earn module, a card program, a send.
/// @dev The core transfers exactly `maxInput` of `token` before the call. Before returning, the module transfers to
///      the core either its output in `returnToken` (consuming all input) or the unused input (`returnToken == token`),
///      and keeps nothing. A module accepts only the core it binds at deployment.
interface IZoneModule {
    function execute(
        uint32 zoneId,
        uint64 orgId,
        address token,
        uint256 maxInput,
        address returnToken,
        bytes calldata data
    ) external;
}
