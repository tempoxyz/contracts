// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

import { IActionAdmission } from "../../interfaces/zone/IZoneAction.sol";

/// @notice An issuer's optional source list. Each permission is for one immutable receiver and one Portal/org.
///         Neither this list nor the issuer can spend, choose a destination, change a receiver or block an open exit.
contract ZoneAdmission is IActionAdmission {
    address public immutable issuer;
    mapping(address receiver => mapping(address portal => mapping(uint64 org => bytes32))) public active;
    uint256 private _revision;

    event AdmissionChanged(address indexed receiver, address indexed portal, uint64 indexed org, bytes32 admission);
    error NotIssuer();
    error InvalidAdmission();

    constructor(address issuer_) {
        if (issuer_ == address(0)) revert InvalidAdmission();
        issuer = issuer_;
    }

    /// @notice Use a fresh unpredictable salt at activation, after draining old requests. Publish the resulting
    ///         admission to wallets. Even a repeated salt cannot reinstate an old authorization.
    function admit(address receiver, address portal, uint64 org, bytes32 salt) external returns (bytes32 id) {
        if (msg.sender != issuer) revert NotIssuer();
        if (
            receiver == address(0) || portal == address(0) || org == 0 || salt == 0
                || active[receiver][portal][org] != 0
        ) {
            revert InvalidAdmission();
        }
        id = keccak256(abi.encode(block.chainid, address(this), receiver, portal, org, ++_revision, salt));
        active[receiver][portal][org] = id;
        emit AdmissionChanged(receiver, portal, org, id);
    }

    /// @notice Reject even queued entries under this approval. A stale revocation cannot remove a new approval.
    function revoke(address receiver, address portal, uint64 org, bytes32 id) external {
        if (msg.sender != issuer) revert NotIssuer();
        if (id == 0 || active[receiver][portal][org] != id) revert InvalidAdmission();
        delete active[receiver][portal][org];
        emit AdmissionChanged(receiver, portal, org, 0);
    }
}
