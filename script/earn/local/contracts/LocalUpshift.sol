// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

import { ERC20 } from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import { IUpshiftVault } from "../../../../src/interfaces/external/upshift/IUpshiftVault.sol";

/// @notice Receipt token of {LocalUpshiftVault}, the venue share the engine holds.
contract LocalUpshiftShareToken is ERC20 {
    address public immutable owner;
    address public vault;

    constructor(address owner_) ERC20("Local Upshift Vault", "upLOCAL") {
        owner = owner_;
    }

    function decimals() public pure override returns (uint8) {
        return 6;
    }

    function setVault(address vault_) external {
        require(msg.sender == owner && vault == address(0));
        vault = vault_;
    }

    function mint(address receiver, uint256 amount) external {
        require(msg.sender == vault);
        _mint(receiver, amount);
    }

    function burn(address holder, uint256 amount) external {
        require(msg.sender == vault);
        _burn(holder, amount);
    }
}

/// @notice Disposable stand-in for an Upshift vault. It follows the vault's rules that {UpshiftEngine}
///         relies on: lagged redemptions are summed per claim date and receiver, stay in the
///         receipt-token supply until claimed, are priced when claimed, and cannot be cancelled; NAV is
///         the asset the vault holds plus a reported external amount, less fees owed; and the operator
///         sets fees, the lag, pauses and a sender whitelist. It is not the vault's bytecode.
contract LocalUpshiftVault is IUpshiftVault {
    error AmountTooLow();
    error DepositsPaused();
    error InvalidAmount();
    error InvalidReceiver();
    error NoSharesForReceiver();
    error NotOperator();
    error NothingToProcess();
    error SenderNotWhitelisted();
    error TooEarly();
    error WithdrawalsPaused();

    uint256 private constant TIMESTAMP_MANIPULATION_WINDOW = 5 minutes;

    address public immutable asset;
    address public immutable lpTokenAddress;
    /// @notice Sets the vault's parameters and may pay a queued redemption before its claim date.
    address public immutable operator;
    uint256 public assetsUpdatedOn;
    uint256 public externalAssets;
    uint256 public totalCollectableFees;
    uint256 public lagDuration = 1 days;
    /// @notice Fees in basis points, on a lagged and on an instant redemption.
    uint256 public withdrawalFee;
    uint256 public instantRedemptionFee;
    uint256 public globalLiabilityShares;
    bool public depositsPaused;
    bool public withdrawalsPaused;
    bool public whitelistEnabled;

    mapping(address => bool) public isWhitelisted;
    mapping(bytes32 => uint256) private _dailyRequirement;
    mapping(bytes32 => mapping(address => uint256)) private _burnableAmounts;
    mapping(bytes32 => address[]) private _receivers;

    modifier onlyOperator() {
        if (msg.sender != operator) revert NotOperator();
        _;
    }

    modifier ifSenderWhitelisted() {
        if (msg.sender != operator && whitelistEnabled && !isWhitelisted[msg.sender]) revert SenderNotWhitelisted();
        _;
    }

    constructor(address asset_, address lpToken_, address operator_) {
        asset = asset_;
        lpTokenAddress = lpToken_;
        operator = operator_;
        assetsUpdatedOn = block.timestamp;
    }

    // --- operator controls ---

    /// @notice Reports the assets held outside the vault and refreshes the NAV report time.
    function updateTotalAssets(uint256 externalAssets_) external onlyOperator {
        externalAssets = externalAssets_;
        assetsUpdatedOn = block.timestamp;
    }

    /// @notice Moves idle assets to the operator and reports them as external, leaving NAV unchanged.
    function deployCapital(uint256 amount) external onlyOperator {
        require(IERC20(asset).transfer(operator, amount));
        externalAssets += amount;
    }

    function setFees(uint256 withdrawalFeeBps, uint256 instantFeeBps) external onlyOperator {
        require(withdrawalFeeBps <= 1e4 && instantFeeBps <= 1e4);
        withdrawalFee = withdrawalFeeBps;
        instantRedemptionFee = instantFeeBps;
    }

    function setLagDuration(uint256 lagDuration_) external onlyOperator {
        lagDuration = lagDuration_;
    }

    function setPaused(bool deposits, bool withdrawals) external onlyOperator {
        depositsPaused = deposits;
        withdrawalsPaused = withdrawals;
    }

    function setWhitelist(bool enabled, address account, bool whitelisted) external onlyOperator {
        whitelistEnabled = enabled;
        isWhitelisted[account] = whitelisted;
    }

    // --- vault ---

    function deposit(address assetIn, uint256 amountIn, address receiverAddr)
        external
        ifSenderWhitelisted
        returns (uint256 shares)
    {
        if (depositsPaused) revert DepositsPaused();
        if (amountIn == 0) revert InvalidAmount();
        if (receiverAddr == address(0) || receiverAddr == address(this)) revert InvalidReceiver();
        if (whitelistEnabled && !isWhitelisted[receiverAddr]) revert SenderNotWhitelisted();
        (shares,) = previewDeposit(assetIn, amountIn);
        require(IERC20(asset).transferFrom(msg.sender, address(this), amountIn));
        LocalUpshiftShareToken(lpTokenAddress).mint(receiverAddr, shares);
    }

    function instantRedeem(uint256 shares, address receiverAddr) external ifSenderWhitelisted {
        if (withdrawalsPaused) revert WithdrawalsPaused();
        if (receiverAddr == address(0) || receiverAddr == address(this)) revert InvalidReceiver();
        if (shares == 0) revert InvalidAmount();
        (uint256 assetsAmount, uint256 assetsAfterFee) = previewRedemption(shares, true);
        if (assetsAfterFee == 0) revert AmountTooLow();
        totalCollectableFees += assetsAmount - assetsAfterFee;
        LocalUpshiftShareToken(lpTokenAddress).burn(msg.sender, shares);
        require(IERC20(asset).transfer(receiverAddr, assetsAfterFee));
    }

    function requestRedeem(uint256 shares, address receiverAddr)
        external
        ifSenderWhitelisted
        returns (uint256 claimableEpoch, uint256 year, uint256 month, uint256 day)
    {
        if (withdrawalsPaused) revert WithdrawalsPaused();
        if (receiverAddr == address(0) || receiverAddr == address(this)) revert InvalidReceiver();
        if (shares == 0) revert InvalidAmount();
        (, uint256 assetsAfterFee) = previewRedemption(shares, false);
        if (assetsAfterFee == 0) revert AmountTooLow();

        uint256 claimDay = (block.timestamp + TIMESTAMP_MANIPULATION_WINDOW + lagDuration) / 1 days;
        (year, month, day) = _daysToDate(claimDay);
        claimableEpoch = claimDay * 1 days;
        bytes32 cluster = keccak256(abi.encode(year, month, day));

        globalLiabilityShares += shares;
        _dailyRequirement[cluster] += shares;
        if (_burnableAmounts[cluster][receiverAddr] == 0) _receivers[cluster].push(receiverAddr);
        _burnableAmounts[cluster][receiverAddr] += shares;

        require(IERC20(lpTokenAddress).transferFrom(msg.sender, address(this), shares));
    }

    function claim(uint256 year, uint256 month, uint256 day, address receiverAddr)
        external
        ifSenderWhitelisted
        returns (uint256 shares, uint256 assetsAfterFee)
    {
        if (withdrawalsPaused) revert WithdrawalsPaused();
        bytes32 cluster = keccak256(abi.encode(year, month, day));
        shares = _burnableAmounts[cluster][receiverAddr];
        if (shares == 0) revert NoSharesForReceiver();
        _requireClaimable(year, month, day);
        assetsAfterFee = _pay(cluster, receiverAddr, shares);
        address[] storage receivers = _receivers[cluster];
        for (uint256 i = 0; i < receivers.length; i++) {
            if (receivers[i] != receiverAddr) continue;
            receivers[i] = receivers[receivers.length - 1];
            receivers.pop();
            break;
        }
    }

    /// @notice Pays up to `maxLimit` receivers queued for the date. Anyone may call it from the claim date.
    function processAllClaimsByDate(uint256 year, uint256 month, uint256 day, uint256 maxLimit) external {
        if (withdrawalsPaused) revert WithdrawalsPaused();
        bytes32 cluster = keccak256(abi.encode(year, month, day));
        if (_dailyRequirement[cluster] == 0) revert NothingToProcess();
        _requireClaimable(year, month, day);
        address[] storage receivers = _receivers[cluster];
        for (uint256 n = 0; n < maxLimit && receivers.length != 0; n++) {
            address receiverAddr = receivers[receivers.length - 1];
            receivers.pop();
            _pay(cluster, receiverAddr, _burnableAmounts[cluster][receiverAddr]);
        }
    }

    function _pay(bytes32 cluster, address receiverAddr, uint256 shares) private returns (uint256 assetsAfterFee) {
        uint256 assetsAmount;
        (assetsAmount, assetsAfterFee) = previewRedemption(shares, false);
        _burnableAmounts[cluster][receiverAddr] = 0;
        _dailyRequirement[cluster] -= shares;
        globalLiabilityShares -= shares;
        totalCollectableFees += assetsAmount - assetsAfterFee;
        LocalUpshiftShareToken(lpTokenAddress).burn(address(this), shares);
        require(IERC20(asset).transfer(receiverAddr, assetsAfterFee));
    }

    function _requireClaimable(uint256 year, uint256 month, uint256 day) private view {
        if (
            lagDuration > 0 && msg.sender != operator
                && block.timestamp + TIMESTAMP_MANIPULATION_WINDOW < _daysFromDate(year, month, day) * 1 days
        ) revert TooEarly();
    }

    // --- views ---

    function getTotalAssets() public view returns (uint256) {
        uint256 valuation = IERC20(asset).balanceOf(address(this)) + externalAssets;
        return totalCollectableFees < valuation ? valuation - totalCollectableFees : 0;
    }

    /// @notice The receipt tokens a deposit mints, and the deposit in the reference asset, as an Upshift
    ///         vault previews it.
    function previewDeposit(address assetIn, uint256 amountIn) public view returns (uint256 shares, uint256) {
        require(assetIn == asset);
        uint256 supply = IERC20(lpTokenAddress).totalSupply();
        shares = supply == 0 ? amountIn : amountIn * supply / getTotalAssets();
        return (shares, amountIn);
    }

    function previewRedemption(uint256 shares, bool isInstant)
        public
        view
        returns (uint256 assetsAmount, uint256 assetsAfterFee)
    {
        uint256 supply = IERC20(lpTokenAddress).totalSupply();
        assetsAmount = supply == 0 ? shares : shares * getTotalAssets() / supply;
        uint256 fee = isInstant ? instantRedemptionFee : withdrawalFee;
        assetsAfterFee = assetsAmount - fee * assetsAmount / 1e4;
    }

    function getBurnableAmountByReceiver(uint256 year, uint256 month, uint256 day, address receiverAddr)
        external
        view
        returns (uint256)
    {
        return _burnableAmounts[keccak256(abi.encode(year, month, day))][receiverAddr];
    }

    function getRequirementByDate(uint256 year, uint256 month, uint256 day) external view returns (uint256) {
        return _dailyRequirement[keccak256(abi.encode(year, month, day))];
    }

    // Civil dates from days since 1970-01-01, as in BokkyPooBah's DateTime library.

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
