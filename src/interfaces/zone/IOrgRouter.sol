// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

import { EncryptedDepositPayload } from "../external/tempo/IZone.sol";

/// @title IOrgRouter
/// @notice One ownerless router for every Zone's withdrawal callbacks, scoped by the sender's ZoneIdentity org.
/// @dev Specified in docs/zone/org-router.md; not implemented yet. The router authenticates the Messenger and the
///      source Zone's Factory-registered Portal, reads `callbackSenderOrg()` from that Portal and rejects org 0.
///      It holds no route of its own: an EarnVault's operator grants orgs its vault, and a Zone's Portal admin
///      grants orgs spenders. Org IDs are unique only within a Zone, so every grant names the Zone.
interface IOrgRouter {
    enum Op {
        Deposit,
        Redeem,
        Spend
    }

    /// @notice Encrypted return to the source Zone; the Portal is never caller-selected.
    struct ZoneReturn {
        uint256 keyIndex;
        EncryptedDepositPayload encrypted;
        address refundRecipient;
    }

    /// @notice Ops 0 and 1. `privateAsset` is the withdrawn token for a deposit and the returned token for a
    ///         redemption; the vault's operator must have granted that pair to the sender's org.
    struct EarnData {
        Op op;
        address vault;
        address privateAsset;
        uint128 minVaultAssets;
        uint128 minEarnShares;
        uint128 minOutputAmount;
        bytes32 actionId;
        ZoneReturn zoneReturn;
    }

    /// @notice Op 2's return of unused input, with a cap on the Portal's deposit fee.
    struct SpendReturn {
        uint256 keyIndex;
        EncryptedDepositPayload encrypted;
        address refundRecipient;
        uint128 maxDepositFee;
    }

    /// @notice Op 2: the spender, the most input it may use, its own data, and the change return.
    struct SpendData {
        Op op;
        address spender;
        uint128 maxInput;
        bytes spenderData;
        SpendReturn zoneReturn;
    }

    /// @notice An org's use of one vault with one private asset.
    /// @dev `pool` and `customerId` are zero when the private asset is the vault asset, and both set otherwise.
    struct EarnGrant {
        bool enabled;
        address pool;
        bytes32 customerId;
    }

    event EarnDeposit(
        bytes32 indexed actionId,
        address indexed earnVault,
        address indexed inputToken,
        uint256 inputAmount,
        uint256 vaultAssets,
        uint256 earnShares,
        bytes32 zoneDepositHash
    );
    event EarnRedeem(
        bytes32 indexed actionId,
        address indexed earnVault,
        address indexed outputToken,
        uint256 earnShares,
        uint256 vaultAssets,
        uint256 outputAmount,
        bytes32 zoneDepositHash
    );
    /// @notice A Spend settled. Carries no senderTag, action ID or Zone account.
    event Spent(address indexed spender, address indexed token, uint256 used, uint256 change, bytes32 zoneDepositHash);

    event EarnGrantUpdated(
        address indexed vault,
        address indexed privateAsset,
        uint32 indexed zoneId,
        uint64 orgId,
        bool enabled,
        address pool,
        bytes32 customerId
    );
    event SpendGrantUpdated(uint32 indexed zoneId, uint64 indexed orgId, address indexed spender, bool allowed);

    error BadFlow();
    error DepositFeeTooHigh(uint128 fee);
    error InsufficientOutput();
    error InvalidEarnGrant();
    error InvalidMaxInput();
    error InvalidSourcePortal();
    error NoEarnGrant();
    error NoSpendGrant();
    error NotPortalAdmin();
    error NotVaultOperator();
    error NotZoneMessenger();
    error OrgNotRevealed();
    error ReentrantCall();
    error ResidualBalance();
    error WrongInputToken();
    error ZeroAddress();
    error ZeroAmount();

    /// @notice Grants or revokes org `orgId` of Zone `zoneId` deposits into and redemptions from `vault` in
    ///         `privateAsset`, converting through the grant's pool at par when it is not the vault asset.
    /// @dev Only `IEarnVault(vault).operator()`. Reverts `InvalidEarnGrant` for an enabled grant whose pool does not
    ///      pair `privateAsset` with the vault asset at equal decimals, or whose pool and customer ID disagree.
    function setEarnGrant(address vault, address privateAsset, uint32 zoneId, uint64 orgId, EarnGrant calldata grant)
        external;

    /// @notice Grants or revokes org `orgId` of Zone `zoneId` the Spend op through `spender`.
    /// @dev Only the admin of `zoneId`'s Factory-registered Portal.
    function setSpendGrant(uint32 zoneId, uint64 orgId, address spender, bool allowed) external;

    /// @notice The grant `setEarnGrant` last set for this vault, private asset, Zone and org.
    function earnGrant(address vault, address privateAsset, uint32 zoneId, uint64 orgId)
        external
        view
        returns (EarnGrant memory);

    /// @notice Whether org `orgId` of Zone `zoneId` may spend through `spender`.
    function spendGrant(uint32 zoneId, uint64 orgId, address spender) external view returns (bool);

    /// @notice Sets the standing maximum approval of `token` to `spender` that a granted op would set on first use.
    /// @dev Permissionless, but only for a pair some op approves: a Zone Portal, a vault with a grant, or a
    ///      grant's pool.
    function warm(address token, address spender) external;
}

/// @title IOrgSpender
/// @notice What a spender implements for `IOrgRouter`'s Spend op.
/// @dev The router transfers exactly `maxInput` of `token` before the call and measures what does not come back,
///      as for `ISpender`. A spender accepts only the release `IOrgRouter` it binds at deployment, and may refuse
///      any Zone and org it does not serve.
interface IOrgSpender {
    /// @notice Pays from the `maxInput` of `token` the router transferred to it, for a member of `orgId` on
    ///         Zone `zoneId`, and transfers all unused input back to the router before returning.
    function spendFrom(uint32 zoneId, uint64 orgId, address token, uint256 maxInput, bytes calldata data) external;
}
