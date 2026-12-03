// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

/// @dev Token whose transferFrom or approve can revert with empty return data.
contract SilentRevertToken {
    uint8 public constant decimals = 6;
    bool public revertTransferFrom;
    bool public revertApprove;
    mapping(address account => uint256 balance) public balanceOf;
    mapping(address owner => mapping(address spender => uint256 amount)) public allowance;

    function setRevertTransferFrom(bool value) external {
        revertTransferFrom = value;
    }

    function setRevertApprove(bool value) external {
        revertApprove = value;
    }

    function mint(address to, uint256 amount) external {
        balanceOf[to] += amount;
    }

    function approve(address spender, uint256 amount) external returns (bool) {
        if (revertApprove) _revertEmpty();
        allowance[msg.sender][spender] = amount;
        return true;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        _move(msg.sender, to, amount);
        return true;
    }

    function transferFrom(address from, address to, uint256 amount) external returns (bool) {
        if (revertTransferFrom) _revertEmpty();
        uint256 allowed = allowance[from][msg.sender];
        require(allowed >= amount, "ALLOWANCE");
        if (allowed != type(uint256).max) allowance[from][msg.sender] = allowed - amount;
        _move(from, to, amount);
        return true;
    }

    function _move(address from, address to, uint256 amount) private {
        require(balanceOf[from] >= amount, "BALANCE");
        balanceOf[from] -= amount;
        balanceOf[to] += amount;
    }

    function _revertEmpty() private pure {
        assembly ("memory-safe") {
            revert(0, 0)
        }
    }
}

interface IGuardMockToken {
    function mint(address to, uint256 amount) external;
    function transfer(address to, uint256 amount) external returns (bool);
    function transferFrom(address from, address to, uint256 amount) external returns (bool);
}

/// @dev EarnVault surface for the reward distributor that mints and reports EarnShares independently and can
/// send part of the pulled assets back to the depositor.
contract MisreportingRewardVault {
    address public immutable asset;
    address public immutable earnShare;
    uint256 public mintedShares;
    uint256 public reportedShares;
    uint256 public returnedAssets;

    constructor(address asset_, address earnShare_) {
        asset = asset_;
        earnShare = earnShare_;
    }

    function setShares(uint256 minted, uint256 reported) external {
        mintedShares = minted;
        reportedShares = reported;
    }

    function setReturnedAssets(uint256 amount) external {
        returnedAssets = amount;
    }

    function deposit(uint256 assets, address receiver, uint256) external returns (uint256) {
        IGuardMockToken(asset).transferFrom(msg.sender, address(this), assets);
        if (returnedAssets != 0) IGuardMockToken(asset).transfer(msg.sender, returnedAssets);
        if (mintedShares != 0) IGuardMockToken(earnShare).mint(receiver, mintedShares);
        return reportedShares;
    }
}

/// @dev Contribution target that pulls contributed assets from its caller.
contract ContributionTargetMock {
    address public immutable asset;
    uint256 public contributed;

    constructor(address asset_) {
        asset = asset_;
    }

    function accrueFees() external pure returns (uint256, uint256) {
        return (0, 0);
    }

    function totalEarnShares() external pure returns (uint256) {
        return 1;
    }

    function contribute(uint256 assets) external returns (uint256) {
        IGuardMockToken(asset).transferFrom(msg.sender, address(this), assets);
        contributed += assets;
        return assets;
    }
}
