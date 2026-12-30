// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

import { ITIP20 } from "tempo-std/interfaces/ITIP20.sol";
import { ITIP403Registry } from "tempo-std/interfaces/ITIP403Registry.sol";
import { StdPrecompiles } from "tempo-std/StdPrecompiles.sol";

import {
    IWithdrawalReceiver,
    IZoneFactory,
    IZonePortal,
    ZONE_FACTORY_ADDRESS,
    ZONE_MESSENGER_ADDRESS
} from "../interfaces/external/tempo/IZone.sol";
import { IZoneEndpoint, Instruction, Route } from "../interfaces/endpoints/IZoneEndpoint.sol";
import { IZonePortalFees } from "../interfaces/zone/IZonePortalFees.sol";

/// @dev T15 additions. An undisclosed org and an unassigned sender both read as zero.
interface IOrgPortal is IZonePortal, IZonePortalFees {
    /// @dev TIP-1167: the only error a return outside a callback raises, whatever its arguments.
    error NoActiveCallback();

    function callbackSenderOrg() external view returns (uint64);
    function isIdentityEnforced() external view returns (bool);
    /// @dev TIP-1167: credits the fallback recipient of the withdrawal being delivered, which the Outbox
    ///      requires to be its sender. Not on any Portal until a later hardfork.
    function returnToZone(address token, uint128 amount) external returns (bytes32);
}

/// @notice Shared transport for one product. No arbitrary calls, payer addresses or cross-Portal returns.
/// @dev Only an authenticated callback from the route's Portal and org can spend its input. There is no
///      sweep or executor role. Until a Portal's returns are activated, the return recipient is a ciphertext the
///      withdrawal's signer chose and is not checked here; afterwards the Portal returns to its sender.
abstract contract ZoneEndpoint is IZoneEndpoint {
    IZoneFactory internal constant FACTORY = IZoneFactory(ZONE_FACTORY_ADDRESS);
    /// @dev Every Portal, including one not created yet, is this prefix followed by its Zone ID.
    bytes12 private constant _PORTAL_PREFIX = 0x5Ad000000000000000000000;
    /// @dev Every TIP-20, including one not created yet. TIP-20 transfers to any of these addresses revert.
    bytes12 private constant _TIP20_PREFIX = 0x20C000000000000000000000;
    /// @notice Registers and unregisters routes. Cannot rewrite one: an ID only ever holds its own terms.
    ///         Transfer is two-step so a multisig can take over or rotate.
    address public operator;
    address public pendingOperator;
    uint64 private immutable _messengerOnly;
    bool private transient _busy;

    mapping(bytes32 id => Route) private _routes;
    mapping(bytes32 scope => mapping(bytes32 ref => bool)) private _settled;
    /// @inheritdoc IZoneEndpoint
    mapping(address portal => bool) public returnsActive;

    error Unauthorized();
    error InvalidRoute();
    error InvalidSource();
    error InvalidInstruction();
    error AlreadySettled();
    error IncorrectAmount();
    error UnexpectedAllowance();
    error ReturnsUnavailable();
    error InvalidSeed();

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

    /// @inheritdoc IZoneEndpoint
    function register(Route calldata r, bytes calldata encoded) external onlyOperator returns (bytes32 id) {
        id = _install(r, keccak256(encoded));
        _configure(id, r, encoded);
    }

    /// @inheritdoc IZoneEndpoint
    function isSettled(bytes32 id, bytes32 ref) external view returns (bool) {
        return _settled[_scope(id)][ref];
    }

    /// @inheritdoc IZoneEndpoint
    /// @dev Nominating the current operator cancels a pending transfer and leaves none pending.
    function transferOperator(address next) external onlyOperator {
        if (next == address(0)) revert Unauthorized();
        if (next == operator) next = address(0);
        pendingOperator = next;
        emit PendingOperatorSet(next);
    }

    /// @inheritdoc IZoneEndpoint
    function acceptOperator() external {
        if (_busy || msg.sender != pendingOperator) revert Unauthorized();
        address previous = operator;
        operator = msg.sender;
        delete pendingOperator;
        emit OperatorTransferred(previous, msg.sender);
        emit PendingOperatorSet(address(0));
    }

    /// @dev Replacing any term, including the product terms, creates a different signed route. Registering the
    ///      same terms again after unregister restores the same ID, with its used references still used.
    function _install(Route calldata r, bytes32 binding) internal returns (bytes32 id) {
        if (
            r.org == 0 || !FACTORY.isZonePortal(r.portal) || !_literalRecipient(r.recovery)
                || !StdPrecompiles.TIP20_FACTORY.isTIP20(r.input) || !StdPrecompiles.TIP20_FACTORY.isTIP20(r.output)
        ) revert InvalidRoute();
        id = keccak256(abi.encode(block.chainid, address(this), r, binding));
        if (_routes[id].portal != address(0)) revert InvalidRoute();
        _routes[id] = r;
        emit Configured(id, r.portal, r.org);
    }

    /// @dev Decodes and checks the product terms, refusing any encoding but the exact one, and stores them.
    function _configure(bytes32 id, Route calldata r, bytes calldata encoded) internal virtual;

    /// @dev Deletes the product terms, so terms(id) reads zero again.
    function _clear(bytes32 id) internal virtual;

    /// @inheritdoc IZoneEndpoint
    /// @dev Keeps the used references, so re-registering cannot replay one.
    function unregister(bytes32 id) external onlyOperator {
        if (_routes[id].portal == address(0)) revert InvalidRoute();
        delete _routes[id];
        _clear(id);
        emit Unregistered(id);
    }

    /// @inheritdoc IZoneEndpoint
    /// @dev The operator picks the moment, after withdrawals requested before the fork have drained. Only a
    ///      Portal with TIP-1167 rejects this probe with NoActiveCallback; an older Portal has no such function,
    ///      so a mistaken activation cannot strand every callback on that Portal. No way back.
    // The Factory registers no zero Portal.
    // forge-lint: disable-next-line(missing-zero-check)
    function activateReturns(address portal) external onlyOperator {
        if (returnsActive[portal] || !FACTORY.isZonePortal(portal)) revert ReturnsUnavailable();
        // The probe moves nothing, and setting the flag again is idempotent.
        // forge-lint: disable-next-line(reentrancy-no-eth)
        (bool ok, bytes memory reason) = portal.call(abi.encodeCall(IOrgPortal.returnToZone, (address(0), 0)));
        if (ok || keccak256(reason) != keccak256(abi.encodePacked(IOrgPortal.NoActiveCallback.selector))) {
            revert ReturnsUnavailable();
        }
        returnsActive[portal] = true;
        emit ReturnsActivated(portal);
    }

    /// @inheritdoc IZoneEndpoint
    function seed(address token) external nonReentrant {
        if (!StdPrecompiles.TIP20_FACTORY.isTIP20(token) || _balance(token) != 0) revert InvalidSeed();
        // _busy is set for the whole call; the modifier clears it only on exit.
        // forge-lint: disable-next-line(reentrancy-no-eth)
        StdPrecompiles.TIP403_REGISTRY.setReceivePolicy(1, 1, address(0));
        // forge-lint: disable-next-line(reentrancy-no-eth)
        if (!ITIP20(token).transferFrom(msg.sender, address(this), 1) || _balance(token) != 1) revert InvalidSeed();
        _close();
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
        if (msg.sender != ZONE_MESSENGER_ADDRESS || FACTORY.zones(zoneId).portal != portal) {
            revert InvalidSource();
        }
        Instruction memory i = abi.decode(data, (Instruction));
        Route memory r = route(i.route);
        // An unknown or unregistered ID has no Portal.
        if (r.portal != portal || r.input != input) revert InvalidRoute();
        if (!IOrgPortal(portal).isIdentityEnforced() || IOrgPortal(portal).callbackSenderOrg() != r.org) {
            revert InvalidSource();
        }
        // A signed last delivery time, not a randomness source.
        // forge-lint: disable-next-line(block-timestamp)
        if (block.timestamp > i.expiry) revert InvalidInstruction();
        // Every callback returns something, so the holder always names a positive net return.
        if (amount == 0 || i.ref == 0 || i.minNet == 0) revert InvalidInstruction();

        bytes32 scope = _scope(i.route);
        if (_settled[scope][i.ref]) revert AlreadySettled();
        _settled[scope][i.ref] = true;
        _settle(r, amount, i);
        return IWithdrawalReceiver.onWithdrawalReceived.selector;
    }

    function _settle(Route memory r, uint128 amount, Instruction memory i) private {
        uint256 inputBase = _balance(r.input) - amount;
        uint256 outputBase = r.input == r.output ? inputBase : _balance(r.output);
        IOrgPortal portal = IOrgPortal(r.portal);
        uint128 fee = portal.calculateDepositFee();
        if (fee > i.feeCap) revert IncorrectAmount();

        // Open only while the product runs. Exact balance checks decide what counts.
        StdPrecompiles.TIP403_REGISTRY.setReceivePolicy(1, 1, address(0));
        uint256 gross = _execute(r, amount, i);
        _close();
        if (gross > type(uint128).max || gross < uint256(fee) + i.minNet) revert IncorrectAmount();

        uint256 beforePortal = ITIP20(r.output).balanceOf(r.portal);
        _approve(r.output, r.portal, gross);
        // forge-lint: disable-next-line(unsafe-typecast)
        uint128 out = uint128(gross);
        // An encrypted deposit's net must also cover the Portal's live bounce-back reserve.
        bytes32 hash = returnsActive[r.portal]
            ? portal.returnToZone(r.output, out)
            : portal.depositEncrypted(r.output, out, i.keyIndex, i.encrypted, r.recovery);
        _spent(r.output, r.portal);
        if (
            hash == 0 || _balance(r.input) != inputBase || _balance(r.output) != outputBase
                || ITIP20(r.output).balanceOf(r.portal) != beforePortal + gross - fee
        ) revert IncorrectAmount();
        _record(r, amount, i, gross, hash);
        emit Settled(i.route, i.ref, hash, amount, gross);
    }

    /// @dev Portals, TIP-20 addresses, TIP-1022 aliases, TIP-1094 deposit addresses, low-numbered precompiles
    ///      and system precompiles (a short prefix followed by zeros, at most a final 1) are not literal L1
    ///      recipients.
    function _literalRecipient(address account) internal view returns (bool) {
        return uint160(account) > type(uint16).max && account != address(this) && account != ZONE_MESSENGER_ADDRESS
            && bytes12(bytes20(account)) != _PORTAL_PREFIX && !FACTORY.isZonePortal(account)
            && bytes12(bytes20(account)) != _TIP20_PREFIX && !StdPrecompiles.ADDRESS_REGISTRY.isVirtualAddress(account)
            && bytes9(bytes20(account) << 32) != bytes9(0xfcfcfcfcfcfcfcfcfc)
            && uint160(account) & type(uint120).max > 1;
    }

    function _whitelist(address[] memory accounts) private returns (uint64) {
        return StdPrecompiles.TIP403_REGISTRY
            .createPolicyWithAccounts(address(this), ITIP403Registry.PolicyType.WHITELIST, accounts);
    }

    function _close() private {
        // forge-lint: disable-next-line(reentrancy-no-eth)
        StdPrecompiles.TIP403_REGISTRY.setReceivePolicy(_messengerOnly, 1, address(0));
    }

    function _balance(address token) internal view returns (uint256) {
        return ITIP20(token).balanceOf(address(this));
    }

    /// @dev Approves amount and one standing unit, which keeps the allowance slot live: refilling it costs far
    ///      less than creating it again (about 250k). The unit is all a dependency can take outside its own call,
    ///      and a callback it takes it from fails the balance checks.
    function _approve(address token, address spender, uint256 amount) internal {
        if (!ITIP20(token).approve(spender, amount + 1)) revert UnexpectedAllowance();
    }

    /// @dev The spender took everything approved but the standing unit.
    function _spent(address token, address spender) internal view {
        if (ITIP20(token).allowance(address(this), spender) != 1) revert UnexpectedAllowance();
    }

    function _scope(bytes32 id) internal view virtual returns (bytes32) {
        return id;
    }
    function _execute(Route memory r, uint128 amount, Instruction memory i) internal virtual returns (uint256 gross);
    /// @dev Product events in addition to Settled.
    function _record(Route memory r, uint128 amount, Instruction memory i, uint256 gross, bytes32 hash)
        internal
        virtual { }
}
