// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

import { IZoneModule } from "./IOrgRouter.sol";

/// @title IEarnModule
/// @notice The Earn module: deposits a private asset into an EarnVault and returns its EarnShare, or redeems
///         EarnShare and returns the private asset, converting at par through a granted pool.
/// @dev Proposal in docs/zone/org-router.md; not implemented. The direction follows the input token: the grant's
///      private asset deposits, the vault's EarnShare redeems. A deposit mints straight to the core; a redemption
///      burns from the module, so a protected EarnShare's policy lists the module as well as the core.
interface IEarnModule is IZoneModule {
    /// @notice `IZoneModule.execute`'s `data`: `abi.encode(EarnCall)`.
    struct EarnCall {
        address vault;
        address privateAsset;
        uint128 minVaultAssets;
        bytes32 actionId;
    }

    /// @notice An org's use of one vault with one private asset.
    /// @dev `pool` and `customerId` are zero when the private asset is the vault asset, and both set otherwise.
    struct VaultGrant {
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
        uint256 earnShares
    );
    event EarnRedeem(
        bytes32 indexed actionId,
        address indexed earnVault,
        address indexed outputToken,
        uint256 earnShares,
        uint256 vaultAssets,
        uint256 outputAmount
    );
    event VaultGrantUpdated(
        address indexed vault,
        address indexed privateAsset,
        uint32 indexed zoneId,
        uint64 orgId,
        bool enabled,
        address pool,
        bytes32 customerId
    );

    error InvalidVaultGrant();
    error NoVaultGrant();
    error NotCore();
    error NotVaultOperator();
    error WrongInputToken();

    /// @notice Grants or revokes org `orgId` of Zone `zoneId` the use of `vault` in `privateAsset`.
    /// @dev Only `IEarnVault(vault).operator()`. Checks the pool pairs `privateAsset` with the vault asset at equal decimals.
    function setVaultGrant(address vault, address privateAsset, uint32 zoneId, uint64 orgId, VaultGrant calldata grant)
        external;

    /// @notice The grant `setVaultGrant` last set.
    function vaultGrant(address vault, address privateAsset, uint32 zoneId, uint64 orgId)
        external
        view
        returns (VaultGrant memory);
}
