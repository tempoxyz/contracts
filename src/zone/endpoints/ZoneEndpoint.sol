// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

import { SignatureChecker } from "@openzeppelin/contracts/utils/cryptography/SignatureChecker.sol";
import { ITIP20 } from "tempo-std/interfaces/ITIP20.sol";
import { ITIP403Registry } from "tempo-std/interfaces/ITIP403Registry.sol";
import { StdPrecompiles } from "tempo-std/StdPrecompiles.sol";

import {
    IWithdrawalReceiver,
    IZoneFactory,
    IZonePortal,
    ZONE_FACTORY_ADDRESS,
    ZONE_MESSENGER_ADDRESS
} from "../../interfaces/external/tempo/IZone.sol";
import { IZoneEndpoint, Order, Route } from "../../interfaces/zone/IZoneEndpoint.sol";
import { IZonePortalFees } from "../../interfaces/zone/IZonePortalFees.sol";

/// @dev T15 additions. An undisclosed org and an unassigned sender both read as zero.
interface IOrgPortal is IZonePortal, IZonePortalFees {
    function callbackSenderOrg() external view returns (uint64);
    function isAccessEnforced() external view returns (bool);
    function isIdentityEnforced() external view returns (bool);
}

/// @notice Shared transport for one product. No arbitrary calls, payer addresses or cross-Portal returns.
/// @dev Only an authenticated, checker-signed callback can spend its input. There is no sweep or executor
///      role. Every route is checked: an open return would let a holder credit any org that accepts us.
abstract contract ZoneEndpoint is IZoneEndpoint {
    IZoneFactory internal constant FACTORY = IZoneFactory(ZONE_FACTORY_ADDRESS);
    /// @notice Registers new terms, sets checkers and can retire an ID permanently. Cannot rewrite or
    ///         reactivate one. Transfer is two-step so a multisig can take over or rotate.
    address public operator;
    address public pendingOperator;
    uint64 private immutable _messengerOnly;
    bool private transient _busy;

    /// @notice One signer authority per return path. A receiving org can allow only this address, not a
    ///         route, so every route returning this token to this Portal shares it. Never zero once set.
    mapping(address portal => mapping(address token => address)) public checker;
    mapping(bytes32 id => Route) private _routes;
    mapping(bytes32 id => uint64) private _payoutAssets;
    mapping(bytes32 id => bool) public disabled;
    mapping(bytes32 scope => mapping(bytes32 ref => bool)) public settled;

    error Unauthorized();
    error InvalidRoute();
    error InvalidSource();
    error InvalidOrder();
    error InvalidSignature();
    error AlreadySettled();
    error IncorrectAmount();
    error UnexpectedAllowance();

    constructor(address operator_) {
        if (operator_ == address(0)) revert Unauthorized();
        operator = operator_;
        emit OperatorTransferred(address(0), operator_);
        address[] memory senders = new address[](1);
        senders[0] = ZONE_MESSENGER_ADDRESS;
        _messengerOnly = _whitelist(senders);
        _close();
    }

    modifier onlyOperator() {
        if (_busy || msg.sender != operator) revert Unauthorized();
        _;
    }

    modifier nonReentrant() {
        if (_busy) revert Unauthorized();
        _busy = true;
        _;
        _busy = false;
    }

    function route(bytes32 id) public view returns (Route memory) {
        return _routes[id];
    }

    /// @notice Nominating the current operator cancels a pending transfer.
    function transferOperator(address next) external onlyOperator {
        if (next == address(0)) revert Unauthorized();
        pendingOperator = next;
        emit PendingOperatorSet(next);
    }

    function acceptOperator() external {
        if (_busy || msg.sender != pendingOperator) revert Unauthorized();
        address previous = operator;
        operator = msg.sender;
        delete pendingOperator;
        emit OperatorTransferred(previous, msg.sender);
        emit PendingOperatorSet(address(0));
    }

    /// @notice Rotates the signer for every route on this return path. Orders it signed before stop working.
    /// @dev Use a contract (ERC-1271) for a signer set. There is no unchecked return path.
    function setChecker(address portal, address token, address checker_) external onlyOperator {
        if (checker_ == address(0) || !FACTORY.isZonePortal(portal) || !StdPrecompiles.TIP20_FACTORY.isTIP20(token)) {
            revert InvalidRoute();
        }
        checker[portal][token] = checker_;
        emit CheckerSet(portal, token, checker_);
    }

    /// @dev Replacing any term, including the product binding, creates a different signed route.
    function _install(Route calldata r, address intermediate, bytes32 binding, bytes32 version)
        internal
        returns (bytes32 id)
    {
        if (
            r.org == 0 || r.maxInput == 0 || !FACTORY.isZonePortal(r.portal) || !_literalRecipient(r.recovery)
                || !StdPrecompiles.TIP20_FACTORY.isTIP20(r.input) || !StdPrecompiles.TIP20_FACTORY.isTIP20(r.output)
        ) revert InvalidRoute();
        id = keccak256(abi.encode(block.chainid, address(this), r, binding, version));
        if (_routes[id].portal != address(0) || checker[r.portal][r.output] == address(0)) revert InvalidRoute();
        _routes[id] = r;

        address[] memory tokens = new address[](intermediate == address(0) ? 1 : 2);
        tokens[0] = r.output;
        if (intermediate != address(0)) {
            if (!StdPrecompiles.TIP20_FACTORY.isTIP20(intermediate)) revert InvalidRoute();
            tokens[1] = intermediate;
        }
        _payoutAssets[id] = _whitelist(tokens);
        emit Configured(id, r.portal, r.org);
    }

    /// @notice Stops queued and future callbacks without changing the terms of an outstanding order.
    function disable(bytes32 id) external onlyOperator {
        if (_routes[id].portal == address(0) || disabled[id]) revert InvalidRoute();
        disabled[id] = true;
        emit Disabled(id);
    }

    /// @inheritdoc IZoneEndpoint
    function orderDigest(Order memory o, uint128 amount) public view returns (bytes32) {
        return keccak256(abi.encode(block.chainid, address(this), amount, o));
    }

    /// @inheritdoc IWithdrawalReceiver
    function onWithdrawalReceived(
        uint32 zoneId,
        address portal,
        bytes32,
        address input,
        uint128 amount,
        bytes calldata data
    ) external nonReentrant returns (bytes4) {
        if (msg.sender != ZONE_MESSENGER_ADDRESS || portal == address(0) || FACTORY.zones(zoneId).portal != portal) {
            revert InvalidSource();
        }
        if (data.length > 1024) revert InvalidOrder();
        (Order memory o, bytes memory signature) = abi.decode(data, (Order, bytes));
        Route memory r = route(o.id);
        if (r.portal != portal || r.input != input || disabled[o.id]) revert InvalidRoute();
        if (!IOrgPortal(portal).isIdentityEnforced() || IOrgPortal(portal).callbackSenderOrg() != r.org) {
            revert InvalidSource();
        }
        // A signed last delivery time, not a randomness source.
        // forge-lint: disable-next-line(block-timestamp)
        if (block.timestamp > o.expiry) revert InvalidOrder();
        if (amount == 0 || amount > r.maxInput || o.ref == 0 || keccak256(abi.encode(o, signature)) != keccak256(data))
        {
            revert InvalidOrder();
        }

        bytes32 scope = _scope(o.id);
        if (settled[scope][o.ref]) revert AlreadySettled();
        // Signed before the withdrawal, so nothing races the relay. The reference makes it single use.
        if (!SignatureChecker.isValidSignatureNow(checker[portal][r.output], orderDigest(o, amount), signature)) {
            revert InvalidSignature();
        }
        settled[scope][o.ref] = true;
        _settle(r, amount, o);
        return IWithdrawalReceiver.onWithdrawalReceived.selector;
    }

    function _settle(Route memory r, uint128 amount, Order memory o) private {
        uint256 inputBase = _balance(r.input) - amount;
        uint256 outputBase = r.input == r.output ? inputBase : _balance(r.output);
        IOrgPortal portal = IOrgPortal(r.portal);
        bool exact = o.minNet == 0;
        if (exact && (r.input != r.output || o.feeCap != 0 || portal.isAccessEnforced())) revert InvalidOrder();
        uint128 fee = exact ? 0 : portal.calculateDepositFee();
        if (fee > o.feeCap) revert IncorrectAmount();

        // Only the typed product can be running while the endpoint accepts its payout assets.
        StdPrecompiles.TIP403_REGISTRY.setReceivePolicy(1, _payoutAssets[o.id], address(0));
        uint256 gross = _execute(r, amount, o);
        _close();
        if (gross > type(uint128).max || gross < uint256(fee) + o.minNet || _balance(r.output) != outputBase + gross) {
            revert IncorrectAmount();
        }

        // Only an exact stable payment on an open Portal may omit the return.
        if (exact) {
            if (gross != 0) revert IncorrectAmount();
            _record(r, amount, o, 0, 0);
            emit Settled(o.id, o.ref, 0, amount, 0);
            return;
        }
        uint256 beforePortal = ITIP20(r.output).balanceOf(r.portal);
        _approve(r.output, r.portal, gross);
        // The Portal also requires the net deposit to cover its live bounce-back reserve.
        // forge-lint: disable-next-line(unsafe-typecast)
        bytes32 hash = portal.depositEncrypted(r.output, uint128(gross), o.keyIndex, o.encrypted, r.recovery);
        _spent(r.output, r.portal);
        if (
            hash == 0 || _balance(r.input) != inputBase || _balance(r.output) != outputBase
                || ITIP20(r.output).balanceOf(r.portal) != beforePortal + gross - fee
        ) revert IncorrectAmount();
        _record(r, amount, o, gross, hash);
        emit Settled(o.id, o.ref, hash, amount, gross);
    }

    /// @dev TIP-1022 aliases and TIP-1094 deposit addresses are not literal L1 recipients.
    function _literalRecipient(address account) internal view returns (bool) {
        return account != address(0) && account != address(this) && account != ZONE_MESSENGER_ADDRESS
            && !FACTORY.isZonePortal(account) && !StdPrecompiles.TIP20_FACTORY.isTIP20(account)
            && !StdPrecompiles.ADDRESS_REGISTRY.isVirtualAddress(account)
            && bytes9(bytes20(account) << 32) != bytes9(0xfcfcfcfcfcfcfcfcfc);
    }

    function _whitelist(address[] memory accounts) private returns (uint64) {
        return StdPrecompiles.TIP403_REGISTRY
            .createPolicyWithAccounts(address(this), ITIP403Registry.PolicyType.WHITELIST, accounts);
    }

    function _allowPayout(bytes32 id, address token) internal {
        StdPrecompiles.TIP403_REGISTRY.modifyPolicyWhitelist(_payoutAssets[id], token, true);
    }

    function _close() private {
        StdPrecompiles.TIP403_REGISTRY.setReceivePolicy(_messengerOnly, 1, address(0));
    }

    function _balance(address token) internal view returns (uint256) {
        return ITIP20(token).balanceOf(address(this));
    }

    function _approve(address token, address spender, uint256 amount) internal {
        if (!ITIP20(token).approve(spender, amount)) revert UnexpectedAllowance();
    }

    function _spent(address token, address spender) internal view {
        if (ITIP20(token).allowance(address(this), spender) != 0) revert UnexpectedAllowance();
    }

    function _scope(bytes32 id) internal view virtual returns (bytes32) {
        return id;
    }
    function _execute(Route memory r, uint128 amount, Order memory o) internal virtual returns (uint256 gross);
    function _record(Route memory r, uint128 amount, Order memory o, uint256 gross, bytes32 hash) internal virtual;
}
