// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

import { ITIP20, ITIP20Token } from "tempo-std/interfaces/ITIP20.sol";
import { Role } from "tempo-zones/interfaces/IZone.sol";
import { ZoneMessenger } from "tempo-zones/tempo/ZoneMessenger.sol";

import {
    EncryptedDepositPayload,
    IZoneFactory,
    ZONE_FACTORY_ADDRESS,
    ZONE_MESSENGER_ADDRESS,
    ZoneInfo
} from "../../src/interfaces/external/tempo/IZone.sol";
import { FeeConfig, FixedFeeRecipient } from "../../src/interfaces/earn/EarnFeeTypes.sol";
import { IEarnVault } from "../../src/interfaces/earn/IEarnVault.sol";
import { IPropAMMVenue } from "../../src/interfaces/external/propamm/IPropAMMVenue.sol";
import { CardTerms, EarnTerms, Instruction, Route } from "../../src/interfaces/endpoints/IZoneEndpoint.sol";
import { Spend } from "../../src/spend/providers/bridge/interfaces/IBridgeSpender.sol";
import { BridgeCardEndpoint } from "../../src/endpoints/BridgeCardEndpoint.sol";
import { IBridgeSpenderFactory } from "../../src/spend/providers/bridge/interfaces/IBridgeSpenderFactory.sol";
import { ZoneEndpoint } from "../../src/endpoints/ZoneEndpoint.sol";
import { EarnEndpoint } from "../../src/endpoints/EarnEndpoint.sol";
import { TransportHarness } from "./TransportHarness.sol";
import { InventoryMarket } from "./InventoryMarket.sol";
import { TempoEnv } from "../spend/bridge/harness/TempoEnv.sol";

/// @dev Models the Portal's L1 delivery frame and fees, whom a deposit or return credits in the Zone, and the
///      Outbox's fallback rule. No queue, proof or encryption. Access control is only the readbacks the
///      deployment script checks; delivery ignores it. Returns follow TIP-1167. The Messenger, TIP-20s, vault and
///      Bridge program are real. The T15 Docker suite exercises the actual Portal.
contract Delivery {
    uint32 public immutable zone;
    bool public isGatewayOpen = true;
    bool public isAccessEnforced;
    bool public isIdentityEnforced = true;
    address public admin = address(0xfee);
    mapping(address account => Role) public roleOf;
    mapping(address token => bool) public isTokenDisabled;
    uint64 public callbackSenderOrg;
    address private _receiver;
    uint64 private _nonce;
    uint128 public calculateDepositFee = 10_000;
    uint128 public calculateBouncebackFee = 500;
    uint128 public net;
    address public recovery;
    bool public shortCredit;
    bool public missingHash;
    bool public supportsReturns;
    /// @dev Whether the last deposit came through returnToZone.
    bool public returned;
    uint256 public deposits;
    uint64 public requests;
    /// @dev The Outbox keeps the fallback recipient in the Zone. Only the nonce reaches the Portal.
    mapping(uint64 nonce => address) public fallbackOf;
    /// @dev What each Zone account received from deposits and returns, by token.
    mapping(address token => mapping(address account => uint256)) public credited;

    error NoActiveCallback();
    error DepositTooSmall();
    error InvalidFallbackRecipient();
    error CallbackDidNotReturnToZone();

    constructor(uint32 id) {
        zone = id;
    }

    function setIdentity(bool on) external {
        isIdentityEnforced = on;
    }

    function setAccess(bool gatewayOpen, bool accessEnforced) external {
        (isGatewayOpen, isAccessEnforced) = (gatewayOpen, accessEnforced);
    }

    function setRole(address account, Role role) external {
        roleOf[account] = role;
    }

    function setTokenDisabled(address token, bool off) external {
        isTokenDisabled[token] = off;
    }

    function hasRole(address account, Role role) external view returns (bool) {
        return roleOf[account] == role;
    }

    function isTokenEnabled(address token) external view returns (bool) {
        return !isTokenDisabled[token];
    }

    function areDepositsActive(address token) external view returns (bool) {
        return !isTokenDisabled[token];
    }

    function setMissingHash() external {
        missingHash = true;
    }

    function setShortCredit() external {
        shortCredit = true;
    }

    function setFees(uint128 deposit, uint128 bounceback) external {
        calculateDepositFee = deposit;
        calculateBouncebackFee = bounceback;
    }

    /// @dev Activates TIP-1167 on the Portal and the Outbox together. Without it, returnToZone reverts like a
    ///      missing function.
    function setSupportsReturns() external {
        supportsReturns = true;
    }

    /// @dev The Outbox side of a callback withdrawal by the caller.
    function request(address fallbackRecipient) public returns (uint64 nonce) {
        if (supportsReturns && fallbackRecipient != msg.sender) revert InvalidFallbackRecipient();
        nonce = ++requests;
        fallbackOf[nonce] = fallbackRecipient;
    }

    function deliver(
        uint64 nonce,
        address target,
        address token,
        uint128 amount,
        uint64 org,
        bytes32 tag,
        bytes calldata data
    ) public {
        require(_receiver == address(0));
        uint256 before = deposits;
        openFrame(target, org, nonce);
        require(ITIP20(token).transfer(ZONE_MESSENGER_ADDRESS, amount));
        ZoneMessenger(ZONE_MESSENGER_ADDRESS).relayMessage(zone, token, tag, target, amount, 10_000_000, data);
        if (deposits == before) revert CallbackDidNotReturnToZone();
        closeFrame();
    }

    /// @dev A withdrawal by the caller that falls back to the caller, delivered at once.
    function relay(address target, address token, uint128 amount, uint64 org, bytes32 tag, bytes calldata data)
        external
    {
        deliver(request(msg.sender), target, token, amount, org, tag, data);
    }

    /// @dev What the Portal holds while it relays one callback.
    function openFrame(address receiver, uint64 org, uint64 nonce) public {
        (_receiver, callbackSenderOrg, _nonce) = (receiver, org, nonce);
    }

    function closeFrame() public {
        openFrame(address(0), 0, 0);
    }

    function depositEncrypted(
        address token,
        uint128 amount,
        uint256,
        EncryptedDepositPayload calldata encrypted,
        address refund
    ) external returns (bytes32) {
        require(msg.sender == _receiver);
        // The sequencer credits whoever the payload names. This one carries the account in plain text.
        _credit(token, amount, abi.decode(encrypted.ciphertext, (address)));
        recovery = refund;
        returned = false;
        return missingHash ? bytes32(0) : keccak256(abi.encode(token, amount, refund));
    }

    function returnToZone(address token, uint128 amount) external returns (bytes32) {
        require(supportsReturns);
        // First, so a call outside a callback reverts the same way whatever its arguments.
        if (msg.sender != _receiver) revert NoActiveCallback();
        _credit(token, amount, fallbackOf[_nonce]);
        returned = true;
        return keccak256(abi.encode(token, amount, _nonce));
    }

    /// @dev Both kinds of deposit pull the amount, pay the fee out of it and reject one that could not bounce back.
    function _credit(address token, uint128 amount, address account) private {
        uint128 fee = calculateDepositFee;
        if (amount < fee + calculateBouncebackFee) revert DepositTooSmall();
        require(ITIP20(token).transferFrom(msg.sender, address(this), amount));
        uint128 taken = fee + (shortCredit ? 1 : 0);
        if (taken != 0) require(ITIP20(token).transfer(address(0xfee), taken));
        net = amount - fee;
        credited[token][account] += amount - fee;
        ++deposits;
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
    address internal stray = makeAddr("stray");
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

    function setUp() public virtual {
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
        market = new InventoryMarket(address(transport), address(usd), address(unit));
        unit.mint(address(market), 1_000e6);
        buy = transport.registerMarket(_route(first, address(usd), address(unit)), market, 0);
        earn = new EarnEndpoint(address(this));
        entry = _position(first, true, 0);
        exit = _position(first, false, 0);
        cards = new BridgeCardEndpoint(address(this), IBridgeSpenderFactory(address(bridgeFactory)));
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

    function _route(Delivery p, address input, address output) internal view returns (Route memory) {
        return Route(address(p), ORG, input, output, recovery);
    }

    /// @dev Test-only: a nonzero salt gives the route another recovery account, so the same product terms can be
    ///      registered as a second route.
    function _salted(Route memory r, bytes32 salt) internal pure returns (Route memory) {
        if (salt != 0) r.recovery = address(uint160(uint256(keccak256(abi.encode("recovery", salt)))));
        return r;
    }

    function _position(Delivery p, bool deposit, bytes32 salt) internal returns (bytes32) {
        address cash = address(usd);
        address share = address(earnShare);
        return earn.register(
            _salted(_route(p, deposit ? cash : share, deposit ? share : cash), salt),
            abi.encode(EarnTerms(address(earnVault), address(0)))
        );
    }

    function _program(Delivery p, bool fromVault, bytes32 salt) internal returns (bytes32) {
        address token = fromVault ? address(earnShare) : address(usd);
        return cards.register(
            _salted(_route(p, token, token), salt),
            abi.encode(
                CardTerms(
                    SPENDER_ID, settlement, address(IEarnVault(fromVault ? address(earnVault) : address(0))), address(0)
                )
            )
        );
    }

    function _instruction(bytes32 id, uint128 payment) internal view returns (Instruction memory ins) {
        ins.route = id;
        ins.ref = REF;
        ins.expiry = uint64(block.timestamp + 1 hours);
        ins.minNet = 1;
        ins.feeCap = FEE;
        ins.payment = payment;
        ins.encrypted.ciphertext = _sealedTo(address(this));
    }

    /// @dev The 64-byte recipient and memo, in plain text for Delivery.
    function _sealedTo(address account) internal pure returns (bytes memory) {
        return abi.encode(account, bytes32(0));
    }

    /// @dev Callback data: the instruction alone.
    function _data(Instruction memory ins) internal pure returns (bytes memory) {
        return abi.encode(ins);
    }

    function _deliver(Delivery p, address endpoint, address token, uint128 amount, Instruction memory ins) internal {
        p.relay(endpoint, token, amount, ORG, TAG, _data(ins));
    }

    /// @dev Inspect the receiver's precise rejection, which relayMessage otherwise wraps in CallbackRejected.
    function _expectReceiverError(address endpoint, address token, uint128 amount, bytes memory data, bytes4 reason)
        internal
    {
        _expectReceiverError(first, ORG, endpoint, token, amount, data, reason);
    }

    /// @dev As above from another Portal or org. Leaves no trace, so the test can carry on.
    function _expectReceiverError(
        Delivery p,
        uint64 org,
        address endpoint,
        address token,
        uint128 amount,
        bytes memory data,
        bytes4 reason
    ) internal {
        uint256 state = vm.snapshotState();
        p.openFrame(endpoint, org, 0);
        if (amount != 0) {
            vm.prank(address(p));
            require(ITIP20(token).transfer(ZONE_MESSENGER_ADDRESS, amount));
            vm.prank(ZONE_MESSENGER_ADDRESS);
            require(ITIP20(token).transfer(endpoint, amount));
        }
        uint32 zone = p.zone();
        vm.prank(ZONE_MESSENGER_ADDRESS);
        vm.expectRevert(reason);
        ZoneEndpoint(endpoint).onWithdrawalReceived(zone, address(p), TAG, token, amount, data);
        p.closeFrame();
        require(vm.revertToStateAndDelete(state));
    }

    /// @dev Deposit, let the vault earn and charge its fee, then redeem everything. Only the vault moves the value.
    function _checkRoundTrip(
        bytes32 deposit,
        bytes32 redeem,
        address cash,
        uint256 amount,
        uint256 yieldBps,
        uint256 feeBps
    ) internal {
        if (feeBps != 0) {
            FeeConfig memory config;
            config.fixedFeeCount = 1;
            config.fixedFees[0] = FixedFeeRecipient(makeAddr("vault fees"), uint16(feeBps));
            earnVault.setFeeConfig(config);
        }
        uint256 held = ITIP20(cash).balanceOf(address(first));
        // forge-lint: disable-next-line(unsafe-typecast)
        _deliver(first, address(earn), cash, uint128(amount), _instruction(deposit, 0));
        uint128 minted = first.net();
        assertEq(first.credited(address(earnShare), address(this)), minted);
        _accrueYield(yieldBps);
        uint256 assets = earnVault.previewRedeem(minted);
        assertLe(assets, amount + amount * yieldBps / 10_000);
        Instruction memory back = _instruction(redeem, 0);
        // forge-lint: disable-next-line(unsafe-typecast)
        back.minNet = uint128(assets) - FEE;
        _deliver(first, address(earn), address(earnShare), minted, back);
        assertEq(first.credited(cash, address(this)), assets - FEE);
        assertEq(ITIP20(cash).balanceOf(address(first)), held - amount + assets - FEE);
        _assertEmpty(address(earn));
    }

    function _assertEmpty(address endpoint) internal view {
        ITIP20Token[3] memory tokens = [usd, unit, earnShare];
        address[4] memory spenders = [address(earnVault), spender, address(first), address(second)];
        for (uint256 i; i < tokens.length; ++i) {
            assertEq(tokens[i].balanceOf(endpoint), 0);
            for (uint256 j; j < spenders.length; ++j) {
                assertLe(tokens[i].allowance(endpoint, spenders[j]), 1);
            }
        }
    }

    function _rejected() internal {
        vm.expectRevert(ZoneMessenger.CallbackRejected.selector);
    }
}
