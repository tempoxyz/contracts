// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

import { EncryptedDepositPayload } from "../external/tempo/IZone.sol";

/// @title IZoneRewardRelay
/// @notice Delivers Merkle reward payouts owed to Zone accounts into their Zone, as encrypted deposits.
/// @dev Proposal in docs/zone/org-router.md; not implemented. The relay is the leaf recipient of every index the
///      statement builder assigns to a Zone account. Exchange-rate rewards need no relay: Zone-held EarnShare
///      gains value in place.
interface IZoneRewardRelay {
    /// @notice One index's delivery: the distributor proof and the encrypted Zone recipient.
    struct Delivery {
        uint256 index;
        uint256 cumulativeAmount;
        bytes32[] proof;
        uint256 keyIndex;
        EncryptedDepositPayload encrypted;
    }

    event Delivered(address indexed distributor, uint256 indexed index, uint32 indexed zoneId, uint256 amount);

    error NotDeliverer();
    error NothingOwed();

    /// @notice Claims each index's newly owed EarnShare from `distributor` and deposits it into Zone `zoneId`.
    /// @dev Only the deliverer the distributor's owner names: the payload's recipient is not checkable on Tempo.
    function deliver(address distributor, uint32 zoneId, Delivery[] calldata deliveries) external;
}
