// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

import { ITIP20, ITIP20Token } from "tempo-std/interfaces/ITIP20.sol";
import { ZoneMessenger } from "tempo-zones/tempo/ZoneMessenger.sol";

import {
    EncryptedDepositPayload,
    IZoneFactory,
    ZONE_FACTORY_ADDRESS,
    ZONE_MESSENGER_ADDRESS,
    ZoneInfo
} from "../../../../src/interfaces/external/tempo/IZone.sol";
import { IEarnVault } from "../../../../src/interfaces/earn/IEarnVault.sol";
import { IPropAMMVenue } from "../../../../src/interfaces/external/propamm/IPropAMMVenue.sol";
import { Instruction, Route } from "../../../../src/interfaces/zone/IZoneEndpoint.sol";
import { Spend } from "../../../../src/spend/providers/bridge/interfaces/IBridgeSpender.sol";
import { BridgeCardEndpoint } from "../../../../src/spend/providers/bridge/BridgeCardEndpoint.sol";
import { IBridgeSpenderFactory } from "../../../../src/spend/providers/bridge/interfaces/IBridgeSpenderFactory.sol";
import { ZoneEndpoint } from "../../../../src/zone/endpoints/ZoneEndpoint.sol";
import { EarnEndpoint } from "../../../../src/zone/endpoints/EarnEndpoint.sol";
import { TransportHarness } from "../../../zone/endpoints/TransportHarness.sol";
import { InventoryMarket } from "../../../zone/endpoints/InventoryMarket.sol";
import { TempoEnv } from "../harness/TempoEnv.sol";

/// @dev Models the Portal's L1 delivery frame and fee, not the proof or Inbox. The Messenger,
///      TIP-20s, vault and Bridge program are real. The T15 Docker suite exercises the actual Portal.
contract Delivery {
    uint32 public immutable zone;
    bool public constant isGatewayOpen = true;
    bool public isIdentityEnforced = true;
    uint64 public transient callbackSenderOrg;
    address private transient _target;
    uint128 public constant calculateDepositFee = 10_000;
    uint128 public constant calculateBouncebackFee = 500;
    uint128 public net;
    address public recovery;
    bool public shortCredit;
    bool public missingHash;

    constructor(uint32 id) {
        zone = id;
    }

    function setIdentity(bool on) external {
        isIdentityEnforced = on;
    }

    function setMissingHash() external {
        missingHash = true;
    }

    function setShortCredit() external {
        shortCredit = true;
    }

    function relay(address target, address token, uint128 amount, uint64 org, bytes32 tag, bytes calldata data)
        external
    {
        require(_target == address(0));
        _target = target;
        callbackSenderOrg = org;
        require(ITIP20(token).transfer(ZONE_MESSENGER_ADDRESS, amount));
        ZoneMessenger(ZONE_MESSENGER_ADDRESS).relayMessage(zone, token, tag, target, amount, 10_000_000, data);
        require(_target == address(0));
        callbackSenderOrg = 0;
    }

    function depositEncrypted(address token, uint128 amount, uint256, EncryptedDepositPayload calldata, address refund)
        external
        returns (bytes32)
    {
        require(_target == msg.sender && amount >= calculateDepositFee + calculateBouncebackFee);
        _target = address(0);
        require(ITIP20(token).transferFrom(msg.sender, address(this), amount));
        require(ITIP20(token).transfer(address(0xfee), calculateDepositFee + (shortCredit ? 1 : 0)));
        net = amount - calculateDepositFee;
        recovery = refund;
        return missingHash ? bytes32(0) : keccak256(abi.encode(token, amount, refund));
    }
}

/// @dev Pays the right account but returns one unit behind the caller's back.
contract PayWithRebate {
    function publicGetCall(bytes calldata) external pure returns (bytes memory) {
        return abi.encode(true);
    }

    function publicCall(bytes calldata data) external {
        Spend memory s = abi.decode(data[4:], (Spend));
        require(ITIP20(s.token).transferFrom(msg.sender, s.destination, s.amount));
        ITIP20Token(s.token).mint(msg.sender, 1);
    }
}

abstract contract EndpointFixture is TempoEnv {
    bytes32 internal constant TAG = keccak256("source withdrawal");
    bytes32 internal constant REF = keccak256("reference");
    uint128 internal constant AMOUNT = 12e6;
    uint128 internal constant PAYMENT = 10e6;
    uint128 internal constant FEE = 10_000;
    uint64 internal constant ORG = 7;
    uint256 internal checkerKey = uint256(keccak256("checker"));
    address internal checker = vm.addr(checkerKey);
    address internal recovery = makeAddr("recovery");
    Delivery internal first;
    Delivery internal second;
    EarnEndpoint internal earn;
    BridgeCardEndpoint internal cards;
    TransportHarness internal transport;
    InventoryMarket internal market;
    ITIP20Token internal unit;
    bytes32 internal entry;
    bytes32 internal exit;
    bytes32 internal buy;
    bytes32 internal stable;
    bytes32 internal shares;

    function setUp() public {
        _deployTempo();
        vm.etch(ZONE_FACTORY_ADDRESS, hex"00");
        vm.etch(ZONE_MESSENGER_ADDRESS, type(ZoneMessenger).runtimeCode);
        vm.mockCall(ZONE_FACTORY_ADDRESS, abi.encodeWithSelector(IZoneFactory.isZonePortal.selector), abi.encode(false));
        first = _portal(1);
        second = _portal(2);
        _mintUsd(address(first), 2_000e6);
        _mintUsd(address(second), 2_000e6);
        _depositEarn(address(first), 1_000e6);
        _depositEarn(address(second), 1_000e6);

        unit = _createToken("Inventory", "INV");
        transport = new TransportHarness(address(this));
        _checkPaths(address(transport));
        market = new InventoryMarket(address(transport), address(usd), address(unit));
        unit.mint(address(market), 1_000e6);
        buy = transport.registerMarket(_route(first, address(usd), address(unit)), market, 0);
        earn = new EarnEndpoint(address(this));
        _checkPaths(address(earn));
        entry = _position(first, true, 0);
        exit = _position(first, false, 0);
        cards = new BridgeCardEndpoint(address(this), IBridgeSpenderFactory(address(bridgeFactory)));
        _checkPaths(address(cards));
        stable = _program(first, false, 0);
        shares = _program(first, true, 0);
    }

    function _portal(uint32 id) private returns (Delivery p) {
        p = new Delivery(id);
        ZoneInfo memory info;
        info.portal = address(p);
        info.zoneId = id;
        vm.mockCall(ZONE_FACTORY_ADDRESS, abi.encodeCall(IZoneFactory.zones, (id)), abi.encode(info));
        vm.mockCall(ZONE_FACTORY_ADDRESS, abi.encodeCall(IZoneFactory.isZonePortal, (address(p))), abi.encode(true));
    }

    /// @dev One checker for every return path of an endpoint in this fixture.
    function _checkPaths(address endpoint) internal {
        address[3] memory tokens = [address(usd), address(unit), address(earnShare)];
        for (uint256 i; i < tokens.length; ++i) {
            ZoneEndpoint(endpoint).setChecker(address(first), tokens[i], checker);
            ZoneEndpoint(endpoint).setChecker(address(second), tokens[i], checker);
        }
    }

    function _route(Delivery p, address input, address output) internal view returns (Route memory) {
        return Route(address(p), ORG, input, output, recovery, 100e6);
    }

    function _position(Delivery p, bool deposit, bytes32 version) internal returns (bytes32) {
        address cash = address(usd);
        address share = address(earnShare);
        return earn.registerVault(
            _route(p, deposit ? cash : share, deposit ? share : cash),
            IEarnVault(address(earnVault)),
            IPropAMMVenue(address(0)),
            0,
            deposit,
            version
        );
    }

    function _program(Delivery p, bool fromVault, bytes32 version) internal returns (bytes32) {
        address token = fromVault ? address(earnShare) : address(usd);
        return cards.registerProgram(
            _route(p, token, token),
            SPENDER_ID,
            settlement,
            address(usd),
            IEarnVault(fromVault ? address(earnVault) : address(0)),
            version
        );
    }

    function _instruction(bytes32 id, uint128 payment) internal view returns (Instruction memory ins) {
        ins.route = id;
        ins.ref = REF;
        ins.expiry = uint64(block.timestamp + 1 hours);
        ins.minNet = 1;
        ins.feeCap = FEE;
        ins.payment = payment;
        ins.encrypted.ciphertext = new bytes(64);
    }

    /// @dev Callback data with the checker's signature over this instruction and input amount.
    function _signed(address endpoint, Instruction memory ins, uint128 amount) internal view returns (bytes memory) {
        return _signedBy(checkerKey, endpoint, ins, amount);
    }

    function _signedBy(uint256 key, address endpoint, Instruction memory ins, uint128 amount)
        internal
        view
        returns (bytes memory)
    {
        // Computed here, not by calling the endpoint, so an expected revert still applies to the relay.
        bytes32 digest = keccak256(abi.encode(block.chainid, endpoint, amount, ins));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(key, digest);
        return abi.encode(ins, abi.encodePacked(r, s, v));
    }

    function _deliver(Delivery p, address endpoint, address token, uint128 amount, Instruction memory ins) internal {
        p.relay(endpoint, token, amount, ORG, TAG, _signed(endpoint, ins, amount));
    }

    /// @dev Inspect the receiver's precise rejection, which relayMessage otherwise wraps in CallbackRejected.
    function _expectReceiverError(address endpoint, address token, uint128 amount, bytes memory data, bytes4 reason)
        internal
    {
        vm.mockCall(address(first), abi.encodeCall(first.callbackSenderOrg, ()), abi.encode(ORG));
        if (amount != 0) {
            vm.prank(address(first));
            require(ITIP20(token).transfer(ZONE_MESSENGER_ADDRESS, amount));
            vm.prank(ZONE_MESSENGER_ADDRESS);
            require(ITIP20(token).transfer(endpoint, amount));
        }
        vm.prank(ZONE_MESSENGER_ADDRESS);
        vm.expectRevert(reason);
        ZoneEndpoint(endpoint).onWithdrawalReceived(1, address(first), TAG, token, amount, data);
    }

    function _rejected() internal {
        vm.expectRevert(ZoneMessenger.CallbackRejected.selector);
    }
}
