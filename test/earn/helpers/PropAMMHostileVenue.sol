// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";
import { PropAMMTestOracle } from "./PropAMMEngineMocks.sol";

/// @dev PropAMM venue at the oracle price without rounding credit. It can pull extra base on a sell, pull less
///      quote on a buy, quote another price, time, output or input than it trades at, revoke or redirect the
///      taker's admission, read the taker's views mid-swap, or move the oracle price after accepting a quote.
contract PropAMMHostileVenue {
    address public immutable baseToken;
    address public immutable quoteToken;
    address public immutable oracle;
    bool public constant paused = false;

    uint256 public extraBasePull;
    uint256 public quotePullShortfall;
    uint256 public quotedPriceOffset;
    uint256 public quotedTimeOffset;
    bool public zeroQuote;
    uint256 public extraQuotedInput;
    bool public takerBlocked;
    bool public recipientBlocked;
    address public redirectTo;
    uint256 public movedPrice;
    address public readTarget;
    bool public readAttempted;
    bool public previewWithdrawSucceeded;

    constructor(address base, address quote, address oracle_) {
        baseToken = base;
        quoteToken = quote;
        oracle = oracle_;
    }

    function setExtraBasePull(uint256 value) external {
        extraBasePull = value;
    }

    function setQuotePullShortfall(uint256 value) external {
        quotePullShortfall = value;
    }

    function setQuotedOffsets(uint256 priceOffset, uint256 timeOffset) external {
        quotedPriceOffset = priceOffset;
        quotedTimeOffset = timeOffset;
    }

    function setZeroQuote(bool value) external {
        zeroQuote = value;
    }

    function setExtraQuotedInput(uint256 value) external {
        extraQuotedInput = value;
    }

    function setAdmission(bool takerBlocked_, bool recipientBlocked_, address redirectTo_) external {
        takerBlocked = takerBlocked_;
        recipientBlocked = recipientBlocked_;
        redirectTo = redirectTo_;
    }

    function takerAllowed(address) external view returns (bool) {
        return !takerBlocked;
    }

    function recipientAllowed(address) external view returns (bool) {
        return !recipientBlocked;
    }

    function resolveRecipient(address recipient) external view returns (address) {
        return redirectTo == address(0) ? recipient : redirectTo;
    }

    function setMovedPrice(uint256 value) external {
        movedPrice = value;
    }

    function setReadTarget(address value) external {
        readTarget = value;
    }

    function quoteExactInputFor(address, address, bytes32, bool sell, uint256 amount)
        external
        view
        returns (uint256 out, uint256 price, uint256 observedAt, uint256)
    {
        (price, observedAt) = _quoted();
        out = zeroQuote ? 0 : _out(sell, amount, price - quotedPriceOffset);
    }

    function quoteExactOutputFor(address, address, bytes32, bool, uint256 amount)
        external
        view
        returns (uint256 input, uint256 price, uint256 observedAt, uint256)
    {
        (price, observedAt) = _quoted();
        input = Math.ceilDiv(amount * 1e8, price - quotedPriceOffset) + extraQuotedInput;
    }

    function swapExactInput(
        bool sell,
        uint256 amount,
        uint256 minOut,
        address recipient,
        bytes32,
        bytes32,
        uint256,
        uint256 price,
        uint256,
        uint256 observedAt
    ) external returns (uint256 out) {
        _requireQuote(price, observedAt);
        out = _out(sell, amount, price);
        require(out >= minOut && out != 0, "limit");
        IERC20(sell ? baseToken : quoteToken)
            .transferFrom(msg.sender, address(this), sell ? amount + extraBasePull : amount - quotePullShortfall);
        _afterPull(observedAt);
        IERC20(sell ? quoteToken : baseToken).transfer(recipient, out);
    }

    function swapExactOutput(
        bool,
        uint256 amount,
        uint256 maxIn,
        address recipient,
        bytes32,
        bytes32,
        uint256,
        uint256 price,
        uint256,
        uint256 observedAt
    ) external returns (uint256 input) {
        _requireQuote(price, observedAt);
        input = Math.ceilDiv(amount * 1e8, price);
        require(input <= maxIn, "limit");
        IERC20(baseToken).transferFrom(msg.sender, address(this), input + extraBasePull);
        _afterPull(observedAt);
        IERC20(quoteToken).transfer(recipient, amount);
    }

    /// @dev The oracle observation, shifted by the quote offsets; the price offset is added here and removed
    ///      before pricing, so a quote at another price still trades at the oracle's.
    function _quoted() private view returns (uint256 price, uint256 observedAt) {
        (price, observedAt) = PropAMMTestOracle(oracle).latestPrice();
        price += quotedPriceOffset;
        observedAt -= quotedTimeOffset;
    }

    function _requireQuote(uint256 price, uint256 observedAt) private view {
        (uint256 currentPrice, uint256 currentObservedAt) = PropAMMTestOracle(oracle).latestPrice();
        require(price == currentPrice && observedAt == currentObservedAt, "quote mismatch");
    }

    function _afterPull(uint256 observedAt) private {
        if (readTarget != address(0)) {
            readAttempted = true;
            (previewWithdrawSucceeded,) = readTarget.staticcall(abi.encodeWithSignature("previewWithdraw(uint256)", 1));
        }
        if (movedPrice != 0) PropAMMTestOracle(oracle).set(movedPrice, observedAt);
    }

    function _out(bool sell, uint256 amount, uint256 price) private pure returns (uint256) {
        return sell ? amount * price / 1e8 : amount * 1e8 / price;
    }
}
