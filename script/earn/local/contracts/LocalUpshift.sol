// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

import { ERC20 } from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

import { IERC20Like } from "../../../../src/interfaces/external/IERC20Like.sol";

/// @notice Receipt token of {LocalUpshiftVault}: the venue share the Upshift engine holds. Only the vault
///         mints and burns it.
contract LocalUpshiftReceipt is ERC20 {
    address public immutable vault;

    constructor() ERC20("Local Upshift Vault", "teUPS") {
        vault = msg.sender;
    }

    function decimals() public pure override returns (uint8) {
        return 6;
    }

    function vaultMint(address to, uint256 amount) external {
        require(msg.sender == vault, "NOT_VAULT");
        _mint(to, amount);
    }

    function vaultBurn(address from, uint256 amount) external {
        require(msg.sender == vault, "NOT_VAULT");
        _burn(from, amount);
    }
}

/// @notice Disposable Upshift-compatible tokenized vault for transaction-level local integration tests.
/// @dev Reproduces the external surface and money movement {UpshiftEngine} consumes, following the same
///      queue rules as the Solidity test fixture: lagged redemptions are summed per claim date and
///      receiver, stay in the receipt-token supply until paid, are priced when paid, and cannot be
///      cancelled. NAV is the base asset the vault holds plus a reported external amount. Production
///      Upshift vaults are external and independently owned.
contract LocalUpshiftVault {
    error InvalidAmount();
    error InvalidReceiver();
    error NoSharesForReceiver();
    error NothingToProcess();
    error NotOperator();
    error TooEarly();

    uint256 private constant TIMESTAMP_MANIPULATION_WINDOW = 5 minutes;

    address public immutable asset;
    address public immutable lpTokenAddress;
    /// @notice Reports NAV, sets the lag and pays queued claims at any time, as the vault's operator does.
    address public immutable operator;
    uint256 public assetsUpdatedOn;
    uint256 public externalAssets;
    uint256 public lagDuration = 1 days;
    uint256 public globalLiabilityShares;

    mapping(bytes32 cluster => uint256 shares) private _dailyRequirement;
    mapping(bytes32 cluster => mapping(address receiver => uint256 shares)) private _burnableAmounts;
    mapping(bytes32 cluster => address[] receivers) private _receivers;

    modifier onlyOperator() {
        if (msg.sender != operator) revert NotOperator();
        _;
    }

    constructor(address asset_, address operator_) {
        asset = asset_;
        operator = operator_;
        lpTokenAddress = address(new LocalUpshiftReceipt());
        assetsUpdatedOn = block.timestamp;
    }

    // --- operator controls ---

    function updateTotalAssets(uint256 externalAssets_) external onlyOperator {
        externalAssets = externalAssets_;
        assetsUpdatedOn = block.timestamp;
    }

    function setLagDuration(uint256 lagDuration_) external onlyOperator {
        lagDuration = lagDuration_;
    }

    /// @notice Pays every receiver queued for the date, before its claim date if the operator chooses.
    function processAllClaimsByDate(uint256 year, uint256 month, uint256 day, uint256 maxLimit) external onlyOperator {
        bytes32 cluster = keccak256(abi.encode(year, month, day));
        if (_dailyRequirement[cluster] < 1) revert NothingToProcess();
        address[] storage receivers = _receivers[cluster];
        for (uint256 n = 0; n < maxLimit && receivers.length != 0; n++) {
            address receiverAddr = receivers[receivers.length - 1];
            receivers.pop();
            _pay(cluster, receiverAddr, _burnableAmounts[cluster][receiverAddr]);
        }
    }

    // --- vault ---

    function deposit(address assetIn, uint256 amountIn, address receiverAddr) external returns (uint256 shares) {
        require(assetIn == asset, "ASSET");
        if (amountIn < 1) revert InvalidAmount();
        if (receiverAddr == address(0) || receiverAddr == address(this)) revert InvalidReceiver();
        uint256 supply = LocalUpshiftReceipt(lpTokenAddress).totalSupply();
        shares = supply < 1 ? amountIn : amountIn * supply / getTotalAssets();
        require(IERC20Like(asset).transferFrom(msg.sender, address(this), amountIn), "TRANSFER_FROM");
        LocalUpshiftReceipt(lpTokenAddress).vaultMint(receiverAddr, shares);
    }

    function instantRedeem(uint256 shares, address receiverAddr) external {
        if (receiverAddr == address(0) || receiverAddr == address(this)) revert InvalidReceiver();
        if (shares < 1) revert InvalidAmount();
        (, uint256 assetsAfterFee) = previewRedemption(shares, true);
        LocalUpshiftReceipt(lpTokenAddress).vaultBurn(msg.sender, shares);
        require(IERC20Like(asset).transfer(receiverAddr, assetsAfterFee), "TRANSFER");
    }

    function requestRedeem(uint256 shares, address receiverAddr)
        external
        returns (uint256 claimableEpoch, uint256 year, uint256 month, uint256 day)
    {
        if (receiverAddr == address(0) || receiverAddr == address(this)) revert InvalidReceiver();
        if (shares < 1) revert InvalidAmount();
        uint256 claimDay = (block.timestamp + TIMESTAMP_MANIPULATION_WINDOW + lagDuration) / 1 days;
        (year, month, day) = _daysToDate(claimDay);
        claimableEpoch = claimDay * 1 days;
        bytes32 cluster = keccak256(abi.encode(year, month, day));
        globalLiabilityShares += shares;
        _dailyRequirement[cluster] += shares;
        if (_burnableAmounts[cluster][receiverAddr] == 0) _receivers[cluster].push(receiverAddr);
        _burnableAmounts[cluster][receiverAddr] += shares;
        require(IERC20Like(lpTokenAddress).transferFrom(msg.sender, address(this), shares), "TRANSFER_FROM");
    }

    function claim(uint256 year, uint256 month, uint256 day, address receiverAddr)
        external
        returns (uint256 shares, uint256 assetsAfterFee)
    {
        bytes32 cluster = keccak256(abi.encode(year, month, day));
        shares = _burnableAmounts[cluster][receiverAddr];
        if (shares < 1) revert NoSharesForReceiver();
        if (
            lagDuration > 0 && msg.sender != operator
                && block.timestamp + TIMESTAMP_MANIPULATION_WINDOW < _daysFromDate(year, month, day) * 1 days
        ) revert TooEarly();
        assetsAfterFee = _pay(cluster, receiverAddr, shares);
        address[] storage receivers = _receivers[cluster];
        for (uint256 i = 0; i < receivers.length; i++) {
            if (receivers[i] != receiverAddr) continue;
            receivers[i] = receivers[receivers.length - 1];
            receivers.pop();
            break;
        }
    }

    function _pay(bytes32 cluster, address receiverAddr, uint256 shares) private returns (uint256 assetsAfterFee) {
        (, assetsAfterFee) = previewRedemption(shares, false);
        _burnableAmounts[cluster][receiverAddr] = 0;
        _dailyRequirement[cluster] -= shares;
        globalLiabilityShares -= shares;
        LocalUpshiftReceipt(lpTokenAddress).vaultBurn(address(this), shares);
        require(IERC20Like(asset).transfer(receiverAddr, assetsAfterFee), "TRANSFER");
    }

    // --- views ---

    function getTotalAssets() public view returns (uint256) {
        return IERC20Like(asset).balanceOf(address(this)) + externalAssets;
    }

    /// @notice The fixture charges no fees, so both values are the receipt tokens' share of NAV.
    function previewRedemption(uint256 shares, bool)
        public
        view
        returns (uint256 assetsAmount, uint256 assetsAfterFee)
    {
        uint256 supply = LocalUpshiftReceipt(lpTokenAddress).totalSupply();
        assetsAmount = supply < 1 ? shares : shares * getTotalAssets() / supply;
        assetsAfterFee = assetsAmount;
    }

    function getBurnableAmountByReceiver(uint256 year, uint256 month, uint256 day, address receiverAddr)
        external
        view
        returns (uint256)
    {
        return _burnableAmounts[keccak256(abi.encode(year, month, day))][receiverAddr];
    }

    // --- civil dates (days since 1970-01-01), as in BokkyPooBah's DateTime library ---

    function _daysToDate(uint256 daysSinceEpoch) private pure returns (uint256 year, uint256 month, uint256 day) {
        unchecked {
            int256 l = int256(daysSinceEpoch) + 68_569 + 2_440_588;
            int256 n = (4 * l) / 146_097;
            l = l - (146_097 * n + 3) / 4;
            int256 y = (4000 * (l + 1)) / 1_461_001;
            l = l - (1461 * y) / 4 + 31;
            int256 m = (80 * l) / 2447;
            int256 d = l - (2447 * m) / 80;
            l = m / 11;
            m = m + 2 - 12 * l;
            y = 100 * (n - 49) + y + l;
            (year, month, day) = (uint256(y), uint256(m), uint256(d));
        }
    }

    function _daysFromDate(uint256 year, uint256 month, uint256 day) private pure returns (uint256 daysSinceEpoch) {
        unchecked {
            int256 y = int256(year);
            int256 m = int256(month);
            int256 d = int256(day);
            int256 result = d - 32_075 + (1461 * (y + 4800 + (m - 14) / 12)) / 4
                + (367 * (m - 2 - ((m - 14) / 12) * 12)) / 12 - (3 * ((y + 4900 + (m - 14) / 12) / 100)) / 4 - 2_440_588;
            daysSinceEpoch = uint256(result);
        }
    }
}
