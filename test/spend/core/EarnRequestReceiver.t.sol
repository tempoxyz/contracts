// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

import { StdPrecompiles } from "tempo-std/StdPrecompiles.sol";
import { ITIP403Registry } from "tempo-std/interfaces/ITIP403Registry.sol";

import { EarnVault } from "../../../src/earn/core/EarnVault.sol";
import { CoreMockToken } from "../../earn/helpers/EarnVaultMocks.sol";
import { AsyncGasEngine } from "../gas/EarnAsyncTip20Gas.t.sol";
import { UpshiftTip20GasBase } from "../gas/EarnUpshiftTip20Gas.t.sol";

/// @notice Queued redemptions on a real TIP-20 base asset name only receivers that asset can pay.
contract EarnRequestReceiverTest is UpshiftTip20GasBase {
    /// @dev A TIP-1022 virtual address whose master is not registered.
    address internal constant UNREGISTERED = address(uint160(0x87654321fDfdFdFDfdFDfDfDfdfD000000000001));

    AsyncGasEngine internal engine;

    function setUp() public {
        _createUsd();
        engine = new AsyncGasEngine(CoreMockToken(address(usd)));
        _deployStack(address(engine), bytes32("tempo-earn.request-receiver"));
        engine.setCore(earnVault);
        _fundHolder();
    }

    function test_requestRefusesUnregisteredVirtualReceiver() public {
        _assertRefused(UNREGISTERED);
    }

    function test_requestRefusesReceiverTheAssetPolicyForbids() public {
        address[] memory blocked = new address[](1);
        blocked[0] = makeAddr("request.blocked");
        usd.changeTransferPolicyId(
            StdPrecompiles.TIP403_REGISTRY
                .createPolicyWithAccounts(address(this), ITIP403Registry.PolicyType.BLACKLIST, blocked)
        );
        _assertRefused(blocked[0]);

        vm.prank(holder);
        earnVault.requestRedeem(100e6, "", holder);
        assertEq(earnVault.openRedeemRequestCount(), 1);
    }

    function _assertRefused(address receiver) private {
        uint256 shares = earnShare.balanceOf(holder);
        vm.prank(holder);
        vm.expectRevert(EarnVault.TokenCallFailed.selector);
        earnVault.requestRedeem(100e6, "", receiver);
        assertEq(earnShare.balanceOf(holder), shares);
        assertEq(earnVault.openRedeemRequestCount(), 0);
    }
}
