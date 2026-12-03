// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

// Test-only mocks use simple ERC-20 calls.
// forge-lint: disable-start(erc20-unchecked-transfer)

import { ZONE_MESSENGER_ADDRESS } from "../../../src/interfaces/external/tempo/IZone.sol";
import { MemoMockToken } from "../helpers/PropAMMEngineMocks.sol";

/// @dev Etched at ZONE_MESSENGER_ADDRESS so a contract a router calls mid-callback can call a router back as
///      the messenger, the one caller its authentication admits.
contract MessengerRelay {
    function relay(address target, bytes calldata data) external returns (bool ok, bytes memory result) {
        (ok, result) = target.call(data);
    }
}

/// @dev An EarnVault stand-in with the two functions a router calls. Honest, it pulls the input from its
///      caller and mints the output 1:1; otherwise it pays short, reports and mints an output above
///      uint128, or calls a router back through the messenger and records the outcome.
contract HostileEarnVault {
    enum Mode {
        Honest,
        PayShort,
        PayHuge,
        Reenter
    }

    address public asset;
    address public earnShare;
    Mode public mode;

    address public reentryTarget;
    bytes public reentryCall;
    bool public reentered;
    bool public reentryOk;
    bytes public reentryResult;

    constructor(address asset_, address earnShare_) {
        asset = asset_;
        earnShare = earnShare_;
    }

    function setTokens(address asset_, address earnShare_) external {
        asset = asset_;
        earnShare = earnShare_;
    }

    function setMode(Mode mode_) external {
        mode = mode_;
    }

    function armReentry(address target, bytes calldata data) external {
        reentryTarget = target;
        reentryCall = data;
        reentered = false;
    }

    function deposit(uint256 assets, address receiver, uint256) external returns (uint256 earnShares) {
        MemoMockToken(asset).transferFrom(msg.sender, address(this), assets);
        earnShares = _output(assets);
        MemoMockToken(earnShare).mint(receiver, earnShares);
        if (mode == Mode.Reenter) _reenter();
    }

    function redeem(uint256 earnShares, address receiver, uint256) external returns (uint256 assets) {
        MemoMockToken(earnShare).transferFrom(msg.sender, address(this), earnShares);
        assets = _output(earnShares);
        MemoMockToken(asset).mint(receiver, assets);
        if (mode == Mode.Reenter) _reenter();
    }

    /// @dev Ignores the caller's minimum, as only a router's own checks can catch.
    function _output(uint256 input) private view returns (uint256) {
        if (mode == Mode.PayShort) return input - 1;
        // Truncated to uint128 this is exactly `input`, so a router that narrowed it would return `input`.
        if (mode == Mode.PayHuge) return (uint256(1) << 128) + input;
        return input;
    }

    function _reenter() private {
        reentered = true;
        (reentryOk, reentryResult) = MessengerRelay(ZONE_MESSENGER_ADDRESS).relay(reentryTarget, reentryCall);
    }
}

/// @dev A DirectPropAMM stand-in with the calls a converting router makes. Each swap pulls one unit less
///      than its input and still pays the full output at par, as only a router's input check can catch.
contract ShortPullPool {
    address public baseToken;
    address public quoteToken;
    address public oracle;

    constructor(address baseToken_, address quoteToken_, address oracle_) {
        baseToken = baseToken_;
        quoteToken = quoteToken_;
        oracle = oracle_;
    }

    function swapExactInput(
        bool baseToQuote,
        uint256 amountIn,
        uint256,
        address recipient,
        bytes32,
        bytes32,
        uint256,
        uint256,
        uint256,
        uint256
    ) external returns (uint256 amountOut) {
        (address tokenIn, address tokenOut) = baseToQuote ? (baseToken, quoteToken) : (quoteToken, baseToken);
        MemoMockToken(tokenIn).transferFrom(msg.sender, address(this), amountIn - 1);
        amountOut = amountIn;
        MemoMockToken(tokenOut).mint(recipient, amountOut);
    }
}
