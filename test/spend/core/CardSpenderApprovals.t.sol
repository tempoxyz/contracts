// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

import { Vm } from "forge-std/Vm.sol";
import { ITIP20 } from "tempo-std/interfaces/ITIP20.sol";

import { CardSpend } from "../../../src/spend/CardSpend.sol";
import { ITempoEarnVault } from "../../../src/interfaces/spend/ITempoEarnVault.sol";
import { IERC20Like } from "../../../src/interfaces/external/IERC20Like.sol";
import { CoreEnv } from "./harness/CoreEnv.sol";

/// @notice A vault the provider allows whose answer to one view is cut short (fewer than 32 bytes, or none)
///         while every other answer is whole.
contract ShortAnswerVault {
    address public immutable ASSET;
    address public immutable SHARE;
    bytes4 public shortSelector;
    uint256 public shortLength;

    constructor(address asset_, address share_) {
        ASSET = asset_;
        SHARE = share_;
    }

    function cut(bytes4 selector, uint256 length) external {
        shortSelector = selector;
        shortLength = length;
    }

    fallback(bytes calldata data) external returns (bytes memory answer) {
        bytes4 selector = bytes4(data[:4]);
        if (selector == ITempoEarnVault.asset.selector) {
            answer = abi.encode(ASSET);
        } else if (selector == ITempoEarnVault.earnShare.selector) {
            answer = abi.encode(SHARE);
        } else if (selector == ITempoEarnVault.previewRedeem.selector) {
            answer = abi.encode(abi.decode(data[4:], (uint256)));
        } else {
            revert();
        }
        if (selector == shortSelector) {
            uint256 length = shortLength;
            assembly ("memory-safe") {
                mstore(answer, length)
            }
        }
    }
}

/// @notice The program's standing approvals: `warm`, `warmVault` and a first spend each set a maximum once, and
///         nothing approves again while it stands.
abstract contract CardSpenderApprovalsBase is CoreEnv {
    bytes32 internal constant APPROVAL = keccak256("Approval(address,address,uint256)");

    function _payout() internal pure virtual returns (bool);

    function setUp() public {
        _deployCore();
        _deployMockProgram(_payout());
        usd.mint(router, 1000e6);
    }

    /// @dev Starts counting the program's approvals.
    function _watch() internal {
        vm.recordLogs();
    }

    /// @dev The program's approvals of `token` since `_watch`.
    function _approvals(address token) internal returns (uint256 count) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i = 0; i < logs.length; i++) {
            if (
                logs[i].emitter == token && logs[i].topics.length == 3 && logs[i].topics[0] == APPROVAL
                    && logs[i].topics[1] == bytes32(uint256(uint160(address(program))))
            ) count++;
        }
    }

    function _privateStableSpend(bytes32 ref) internal {
        CardSpend memory s = _stableSpend(pooledWallet, 0, 3e6, ref);
        _routerSpend(address(usd), 5e6, s);
    }
}

contract CardSpenderDirectApprovalsTest is CardSpenderApprovalsBase {
    function _payout() internal pure override returns (bool) {
        return false;
    }

    function test_warmVault_approvesOnce() public {
        _watch();
        program.warmVault(address(earnVault));
        assertEq(_approvals(address(earnShare)), 1);
        assertEq(earnShare.allowance(address(program), address(earnVault)), type(uint256).max);

        _watch();
        program.warmVault(address(earnVault));
        assertEq(_approvals(address(earnShare)), 0, "a standing maximum is not set again");

        _depositEarn(router, 100e6);
        _watch();
        _routerSpend(address(earnShare), earnVault.previewWithdraw(5e6) * 2, _earnSpend(pooledWallet, 0, 5e6, 5e6, "w"));
        assertEq(_approvals(address(earnShare)), 0, "a spend under a standing maximum approves nothing");
        assertEq(usd.balanceOf(pooledWallet), 5e6);
    }

    function test_firstEarnSpendSetsTheStandingApproval() public {
        _depositEarn(router, 100e6);
        uint256 cost = earnVault.previewWithdraw(5e6);

        _watch();
        _routerSpend(address(earnShare), cost * 2, _earnSpend(pooledWallet, 0, 5e6, 5e6, "first"));
        assertEq(_approvals(address(earnShare)), 1);
        assertEq(earnShare.allowance(address(program), address(earnVault)), type(uint256).max);

        _watch();
        _routerSpend(address(earnShare), cost * 2, _earnSpend(pooledWallet, 0, 5e6, 5e6, "second"));
        assertEq(_approvals(address(earnShare)), 0);
        assertEq(usd.balanceOf(pooledWallet), 10e6);
    }

    function test_warm_doesNothingWithoutATarget() public {
        _watch();
        program.warm(address(usd));
        assertEq(_approvals(address(usd)), 0);
        assertEq(usd.allowance(address(program), address(0)), 0);
    }

    /// @dev A vault view answering fewer than 32 bytes counts as no answer: the balance is the stablecoin alone,
    ///      and the read never reverts.
    function test_availableBalance_ignoresShortAnswers() public {
        usd.mint(alice, 1000e6);
        uint256 shares = _depositEarn(alice, 400e6);
        ShortAnswerVault vault = new ShortAnswerVault(address(usd), address(earnShare));
        mock.setVault(address(vault), true);
        assertEq(program.availableBalance(alice, address(usd), address(vault)), 600e6 + shares, "whole answers");

        bytes4[3] memory views = [
            ITempoEarnVault.asset.selector, ITempoEarnVault.earnShare.selector, ITempoEarnVault.previewRedeem.selector
        ];
        for (uint256 i = 0; i < views.length; i++) {
            for (uint256 length = 0; length < 32; length += 31) {
                vault.cut(views[i], length);
                assertEq(program.availableBalance(alice, address(usd), address(vault)), 600e6);
            }
        }
        vault.cut(ITempoEarnVault.previewRedeem.selector, 32);
        assertEq(program.availableBalance(alice, address(usd), address(vault)), 600e6 + shares);
    }

    /// @dev Shares count only in the vault's own asset, through a clean EarnShare word, for a holder with
    ///      shares: otherwise the balance is the token alone, whatever the vault would preview.
    function test_availableBalance_ignoresOtherAssetsDirtySharesAndEmptyHoldings() public {
        usd.mint(alice, 1000e6);
        _depositEarn(alice, 400e6);
        otherUsd.mint(alice, 5e6);
        assertEq(program.availableBalance(alice, address(otherUsd), address(earnVault)), 5e6, "another asset");

        vm.mockCall(
            address(earnVault),
            abi.encodeCall(ITempoEarnVault.earnShare, ()),
            abi.encode(uint256(uint160(address(earnShare))) | (1 << 160))
        );
        assertEq(program.availableBalance(alice, address(usd), address(earnVault)), 600e6, "dirty share word");
        vm.clearMockedCalls();

        vm.mockCall(address(earnVault), abi.encodeCall(ITempoEarnVault.previewRedeem, (0)), abi.encode(uint256(7e6)));
        assertEq(program.availableBalance(bob, address(usd), address(earnVault)), 0, "no shares");
    }
}

contract CardSpenderPayoutApprovalsTest is CardSpenderApprovalsBase {
    function _payout() internal pure override returns (bool) {
        return true;
    }

    function test_warm_approvesTheTargetOnce() public {
        _watch();
        program.warm(address(usd));
        assertEq(_approvals(address(usd)), 1);
        assertEq(usd.allowance(address(program), address(target)), type(uint256).max);

        _watch();
        program.warm(address(usd));
        assertEq(_approvals(address(usd)), 0, "a standing maximum is not set again");

        _watch();
        _privateStableSpend("warm");
        assertEq(_approvals(address(usd)), 0, "a spend under a standing maximum approves nothing");
        assertEq(usd.balanceOf(pooledWallet), 3e6);
    }

    function test_firstSpendSetsTheStandingApproval() public {
        _watch();
        _privateStableSpend("first");
        assertEq(_approvals(address(usd)), 1);
        assertEq(usd.allowance(address(program), address(target)), type(uint256).max);

        _watch();
        _privateStableSpend("second");
        assertEq(_approvals(address(usd)), 0);
        assertEq(usd.balanceOf(pooledWallet), 6e6);
        assertEq(IERC20Like(address(usd)).balanceOf(address(program)), 0);
    }

    function test_warmVault_doesNothingThroughATarget() public {
        _watch();
        program.warmVault(address(earnVault));
        assertEq(_approvals(address(earnShare)), 0);
        assertEq(ITIP20(address(earnShare)).allowance(address(program), address(earnVault)), 0);
    }
}
