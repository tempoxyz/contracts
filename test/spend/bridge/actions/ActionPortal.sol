// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

import { ITIP20 } from "tempo-std/interfaces/ITIP20.sol";
import { ZoneMessenger } from "tempo-zones/tempo/ZoneMessenger.sol";
import { ZONE_MESSENGER_ADDRESS } from "tempo-zones/interfaces/IZone.sol";
import { IActionPortal } from "../../../../src/interfaces/zone/IZoneAction.sol";

/// @dev Models only the proposed Portal frame, not the Outbox proof or Inbox. Transfer and callback use the
///      vendored Messenger and native TIP-20/403. Reverting relay rolls back the whole L1 delivery.
contract ActionPortal is IActionPortal {
    uint32 public immutable zone;
    uint128 public constant calculateDepositFee = 10_000;
    uint128 public constant calculateBouncebackFee = 1_000;
    bool public isAccessEnforced;
    bool public constant isGatewayOpen = true;
    uint64 public transient callbackSenderOrg;
    address private transient _receiver;
    address private transient _output;
    bool private transient _returned;

    uint128 public net;
    bytes32 public head;
    uint64 public nonce;
    bool public legacy;
    enum Fault {
        None,
        AfterPull,
        MissingHash,
        ShortCredit
    }
    Fault public fault;

    constructor(uint32 zoneId) {
        zone = zoneId;
    }

    function configure(bool closed, bool ordinary, Fault failure) external {
        isAccessEnforced = closed;
        legacy = ordinary;
        fault = failure;
    }

    function actionActive() public view returns (bool) {
        return !legacy && msg.sender == _receiver;
    }

    function relay(address receiver, address token, uint128 amount, address output, uint64 org, bytes calldata data)
        external
    {
        require(_receiver == address(0));
        _receiver = receiver;
        _output = output;
        callbackSenderOrg = org;
        ++nonce;
        require(ITIP20(token).transfer(ZONE_MESSENGER_ADDRESS, amount));
        ZoneMessenger(ZONE_MESSENGER_ADDRESS)
            .relayMessage(zone, token, bytes32(uint256(nonce)), receiver, amount, 10_000_000, data);
        require(_returned == (output != address(0)) && (!isAccessEnforced || _returned));
        _receiver = address(0);
        _output = address(0);
        _returned = false;
        callbackSenderOrg = 0;
    }

    function returnToZone(address token, uint128 amount) external returns (bytes32) {
        require(actionActive() && !_returned && token != address(0) && token == _output);
        _returned = true;
        require(ITIP20(token).transferFrom(msg.sender, address(this), amount));
        require(ITIP20(token).transfer(address(0xfee), calculateDepositFee));
        net = amount - calculateDepositFee;
        head = keccak256(abi.encode(token, nonce, net, head));
        require(fault != Fault.AfterPull);
        if (fault == Fault.ShortCredit) require(ITIP20(token).transfer(address(0xfee), 1));
        if (fault == Fault.MissingHash) return 0;
        return head;
    }
}
