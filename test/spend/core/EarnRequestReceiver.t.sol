// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

import { Vm } from "forge-std/Vm.sol";
import { StdPrecompiles } from "tempo-std/StdPrecompiles.sol";
import { IAddressRegistry } from "tempo-std/interfaces/IAddressRegistry.sol";
import { ITIP403Registry } from "tempo-std/interfaces/ITIP403Registry.sol";

import { EarnVault } from "../../../src/earn/core/EarnVault.sol";
import { CoreMockToken } from "../../earn/helpers/EarnVaultMocks.sol";
import { AsyncGasEngine } from "../gas/EarnAsyncTip20Gas.t.sol";
import { UpshiftTip20GasBase } from "../gas/EarnUpshiftTip20Gas.t.sol";

/// @notice Queued redemptions on a real TIP-20 base asset name only receivers that asset can pay.
contract EarnRequestReceiverTest is UpshiftTip20GasBase {
    ITIP403Registry internal constant POLICIES = StdPrecompiles.TIP403_REGISTRY;
    /// @dev TIP-1022 virtual addresses; no master is registered for the second.
    address internal constant VIRTUAL = address(uint160(0x12345678fDFDfDFdFDfdFdfdFDFd000000000001));
    address internal constant UNREGISTERED = address(uint160(0x87654321fDfdFdFDfdFDfDfDfdfD000000000001));

    AsyncGasEngine internal engine;
    address internal receiver = makeAddr("request.receiver");

    function setUp() public {
        _createUsd();
        engine = new AsyncGasEngine(CoreMockToken(address(usd)));
        _deployStack(address(engine), bytes32("tempo-earn.request-receiver"));
        engine.setCore(earnVault);
        _fundHolder();
        usd.mint(address(engine), 1000e6);
    }

    function test_requestRefusesUnregisteredVirtualReceiver() public {
        _assertRefused(UNREGISTERED);
    }

    function test_requestRefusesReceiverTheAssetPolicyForbids() public {
        usd.changeTransferPolicyId(_blacklist(receiver));
        _assertRefused(receiver);
        _request(holder);
    }

    /// @dev The asset's policy never names a virtual address, only the master it credits.
    function test_requestChecksTheMasterOfAVirtualReceiver() public {
        vm.mockCall(
            address(StdPrecompiles.ADDRESS_REGISTRY),
            abi.encodeCall(IAddressRegistry.resolveRecipient, (VIRTUAL)),
            abi.encode(receiver)
        );
        _request(VIRTUAL);
        usd.changeTransferPolicyId(_blacklist(receiver));
        _assertRefused(VIRTUAL);
    }

    /// @dev Only the recipient side of a compound policy decides: a receiver barred from sending can be paid.
    function test_requestChecksOnlyTheRecipientSideOfACompoundPolicy() public {
        uint64 barred = _blacklist(receiver);
        usd.changeTransferPolicyId(POLICIES.createCompoundPolicy(barred, 1, 1));
        _solve(_request(receiver));
        assertEq(usd.balanceOf(receiver), 100e6);

        usd.changeTransferPolicyId(POLICIES.createCompoundPolicy(1, barred, 1));
        _assertRefused(receiver);
    }

    function test_requestQueuesWhileTheAssetIsPaused() public {
        usd.grantRole(usd.PAUSE_ROLE(), address(this));
        usd.grantRole(usd.UNPAUSE_ROLE(), address(this));
        usd.pause();
        bytes32 requestId = _request(receiver);

        usd.unpause();
        _solve(requestId);
        assertEq(usd.balanceOf(receiver), 100e6);
    }

    /// @dev A receive policy (TIP-1028) that excludes the vault and the asset leaves no receipt at request time.
    function test_requestLeavesNoReceiptForAReceiverWhoseReceivePolicyExcludesTheVault() public {
        vm.startPrank(receiver);
        uint64 nobody = POLICIES.createPolicy(receiver, ITIP403Registry.PolicyType.WHITELIST);
        POLICIES.setReceivePolicy(nobody, nobody, receiver);
        vm.stopPrank();
        (bool admitted,) = POLICIES.validateReceivePolicy(address(usd), address(earnVault), receiver);
        assertFalse(admitted);

        vm.recordLogs();
        _request(receiver);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; i++) {
            assertNotEq(logs[i].emitter, address(StdPrecompiles.RECEIVE_POLICY_GUARD));
        }
    }

    function _blacklist(address account) private returns (uint64) {
        address[] memory accounts = new address[](1);
        accounts[0] = account;
        return POLICIES.createPolicyWithAccounts(address(this), ITIP403Registry.PolicyType.BLACKLIST, accounts);
    }

    function _request(address to) private returns (bytes32 requestId) {
        uint256 open = earnVault.openRedeemRequestCount();
        vm.prank(holder);
        requestId = earnVault.requestRedeem(100e6, "", to);
        assertEq(earnVault.pendingRedeem(requestId).receiver, to);
        assertEq(earnVault.openRedeemRequestCount(), open + 1);
    }

    function _solve(bytes32 requestId) private {
        engine.solve(requestId, 100e6);
        assertEq(earnVault.openRedeemRequestCount(), 0);
    }

    function _assertRefused(address to) private {
        uint256 shares = earnShare.balanceOf(holder);
        uint256 open = earnVault.openRedeemRequestCount();
        vm.prank(holder);
        vm.expectRevert(abi.encodeWithSelector(EarnVault.InvalidReceiver.selector, to));
        earnVault.requestRedeem(100e6, "", to);
        assertEq(earnShare.balanceOf(holder), shares);
        assertEq(earnVault.openRedeemRequestCount(), open);
    }
}
