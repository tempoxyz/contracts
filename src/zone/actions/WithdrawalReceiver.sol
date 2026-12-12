// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

import { IActionInput } from "../../interfaces/zone/IZoneAction.sol";
import { StdPrecompiles } from "tempo-std/StdPrecompiles.sol";
import { ITIP20 } from "tempo-std/interfaces/ITIP20.sol";
import { ITIP403Registry } from "tempo-std/interfaces/ITIP403Registry.sol";
import {
    IWithdrawalReceiver,
    IZoneFactory,
    ZONE_FACTORY_ADDRESS,
    ZONE_MESSENGER_ADDRESS
} from "../../interfaces/external/tempo/IZone.sol";

/// @notice One immutable callback input. Subclasses specify a fixed effect; this is not a call router.
/// @dev The Messenger transfers the exact TIP-20 input just before the call. Never take a pre-existing balance
///      as input. Only use this base directly for one-way actions with no return.
abstract contract WithdrawalReceiver is IWithdrawalReceiver, IActionInput {
    address public immutable inputToken;
    bool private transient _entered;

    error InvalidSource();
    error InvalidInput();
    error InvalidTerms();
    error UnexpectedBalance();
    error InvalidAllowance();

    /// @dev Only the Messenger and any fixed payout contracts may send the configured assets. In particular,
    ///      the Portal itself must not be a sender: a plain withdrawal would never invoke the callback.
    // _token checks the input with the native factory, which excludes zero.
    // forge-lint: disable-next-line(missing-zero-check)
    constructor(address input, address[] memory additionalTokens, address[] memory payouts) {
        inputToken = _token(input);
        address[] memory senders = new address[](payouts.length + 1);
        senders[0] = ZONE_MESSENGER_ADDRESS;
        for (uint256 i; i < payouts.length; ++i) {
            address source = payouts[i];
            // Constructor only: each of the fixed payout contracts must not itself be a Portal.
            // forge-lint: disable-next-line(calls-loop)
            if (source.code.length == 0 || IZoneFactory(ZONE_FACTORY_ADDRESS).isZonePortal(source)) {
                revert InvalidSource();
            }
            senders[i + 1] = source;
        }
        address[] memory tokens = new address[](additionalTokens.length + 1);
        tokens[0] = input;
        for (uint256 i; i < additionalTokens.length; ++i) {
            tokens[i + 1] = _token(additionalTokens[i]);
        }
        ITIP403Registry registry = StdPrecompiles.TIP403_REGISTRY;
        ITIP403Registry.PolicyType allow = ITIP403Registry.PolicyType.WHITELIST;
        uint64 from = registry.createPolicyWithAccounts(address(this), allow, senders);
        uint64 assets = registry.createPolicyWithAccounts(address(this), allow, tokens);
        registry.setReceivePolicy(from, assets, address(0));
    }

    function _token(address token) private view returns (address) {
        // Only called at construction for the fixed list of assets.
        // forge-lint: disable-next-line(calls-loop)
        if (!StdPrecompiles.TIP20_FACTORY.isTIP20(token)) revert InvalidInput();
        return token;
    }

    /// @inheritdoc IWithdrawalReceiver
    function onWithdrawalReceived(
        uint32 zoneId,
        address portal,
        bytes32,
        address input,
        uint128 amount,
        bytes calldata data
    ) external returns (bytes4) {
        if (
            _entered || msg.sender != ZONE_MESSENGER_ADDRESS || portal == address(0)
                || IZoneFactory(ZONE_FACTORY_ADDRESS).zones(zoneId).portal != portal
        ) revert InvalidSource();
        if (input != inputToken || amount == 0) revert InvalidInput();
        _entered = true;
        uint256 baseline = _balance(input) - amount;
        _receive(portal, amount, data);
        _checkBalance(input, baseline);
        _entered = false;
        return IWithdrawalReceiver.onWithdrawalReceived.selector;
    }

    function _receive(address portal, uint128 amount, bytes calldata data) internal virtual;

    function _balance(address token) internal view returns (uint256) {
        return ITIP20(token).balanceOf(address(this));
    }

    function _checkBalance(address token, uint256 expected) internal view {
        if (_balance(token) != expected) revert UnexpectedBalance();
    }

    function _approve(address token, address spender, uint256 amount) internal {
        if (!ITIP20(token).approve(spender, amount)) revert InvalidAllowance();
    }

    function _checkSpent(address token, address spender) internal view {
        if (ITIP20(token).allowance(address(this), spender) != 0) revert InvalidAllowance();
    }
}
