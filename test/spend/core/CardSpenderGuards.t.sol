// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

import { SafeTransferLib } from "solady/utils/SafeTransferLib.sol";

import { CardSpend } from "../../../src/spend/CardSpend.sol";
import { CardSpender } from "../../../src/spend/CardSpender.sol";
import { ICardProvider } from "../../../src/interfaces/spend/ICardProvider.sol";
import { IEarnVaultWithdrawCallback } from "../../../src/interfaces/earn/IEarnWithdrawCallback.sol";
import {
    ADDRESS_REGISTRY_ADDRESS,
    IAddressRegistry
} from "../../../src/interfaces/external/tempo/IAddressRegistry.sol";
import { CoreEnv } from "./harness/CoreEnv.sol";
import {
    CallbackReceiverVault,
    CallbackRelay,
    LiteralReceiverVault,
    MockPayoutProvider,
    VirtualAwareToken
} from "./harness/Mocks.sol";

/// @notice A vault that reports the withdraw callback but pays the destination from its own funds without
///         calling back, so it never takes the payer's shares.
contract SkippingCallbackVault is LiteralReceiverVault {
    constructor(address asset_) LiteralReceiverVault(asset_) { }

    function supportsInterface(bytes4 id) external pure returns (bool) {
        return id == type(IEarnVaultWithdrawCallback).interfaceId;
    }

    function withdrawExactWithCallback(uint256 assets, address receiver, uint256) external returns (uint256) {
        SafeTransferLib.safeTransfer(asset, receiver, assets);
        return 0;
    }
}

/// @notice `CardSpender`'s own checks against settings, destinations, vaults and registry answers no honest
///         caller produces, on a program that pays directly.
contract CardSpenderGuardsTest is CoreEnv {
    function setUp() public {
        _deployCore();
        _deployMockProgram(false);
        usd.mint(alice, 1000e6);
        usd.mint(router, 1000e6);
    }

    function test_revert_constructorZeroSettings() public {
        vm.expectRevert(CardSpender.ZeroAddress.selector);
        this.deployCardSpender(ICardProvider(address(0)), address(routerFactory));
        vm.expectRevert(CardSpender.ZeroAddress.selector);
        this.deployCardSpender(ICardProvider(address(mock)), address(0));
        MockPayoutProvider noTarget = new MockPayoutProvider(address(0));
        vm.expectRevert(CardSpender.ZeroAddress.selector);
        this.deployCardSpender(ICardProvider(address(noTarget)), address(routerFactory));
    }

    /// @dev The program never pays itself or the zero address, even where the provider would allow it.
    function test_revert_destinationIsTheProgramOrZero() public {
        address[2] memory destinations = [address(program), address(0)];
        for (uint256 i = 0; i < destinations.length; i++) {
            mock.setDestination(destinations[i], true, true);
            CardSpend memory s = _stableSpend(destinations[i], 0, 1e6, "self");
            vm.prank(alice);
            usd.approve(address(program), 1e6);
            vm.prank(alice);
            vm.expectRevert(abi.encodeWithSelector(CardSpender.DestinationNotAuthorized.selector, destinations[i]));
            program.spend(s);
        }
        assertEq(usd.balanceOf(address(program)), 0);
    }

    /// @dev A vault without the callback is quoted first: a quote above `maxShares` takes nothing from the payer,
    ///      and the same spend capped at the quote settles from the payer's shares.
    function test_revert_publicSpend_quoteAboveMaxSharesWithoutCallback() public {
        LiteralReceiverVault vault = new LiteralReceiverVault(address(usd));
        _fundVault(address(vault));
        VirtualAwareToken share = VirtualAwareToken(vault.earnShare());
        uint256 cost = vault.previewWithdraw(4e6);
        CardSpend memory s = _vaultSpend(address(vault), 4e6);
        s.maxShares = cost - 1;
        _approveShares(address(vault), cost);
        uint256 sharesBefore = share.balanceOf(alice);

        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(CardSpender.ShareCostExceeded.selector, cost, cost - 1));
        program.spend(s);
        assertEq(share.balanceOf(alice), sharesBefore);
        assertEq(usd.balanceOf(pooledWallet), 0);

        s.maxShares = cost;
        vm.prank(alice);
        program.spend(s);
        assertEq(share.balanceOf(alice), sharesBefore - cost);
        assertEq(usd.balanceOf(pooledWallet), 4e6);
    }

    /// @dev A vault that reports the callback but never calls it cannot settle, even when it pays the destination.
    function test_revert_publicSpend_callbackVaultSkipsTheCallback() public {
        SkippingCallbackVault vault = new SkippingCallbackVault(address(usd));
        _fundVault(address(vault));
        CardSpend memory s = _vaultSpend(address(vault), 4e6);
        _approveShares(address(vault), type(uint256).max);
        vm.prank(alice);
        vm.expectRevert(CardSpender.NothingSpent.selector);
        program.spend(s);
    }

    /// @dev Only the spend's own vault may ask for its shares: another contract asking in the vault's place is
    ///      refused, while the same spend settles once the vault asks itself.
    function test_revert_publicSpend_anotherContractAsksForTheShares() public {
        CallbackReceiverVault vault = new CallbackReceiverVault(address(usd));
        _fundVault(address(vault));
        CardSpend memory s = _vaultSpend(address(vault), 4e6);
        _approveShares(address(vault), type(uint256).max);
        vault.setRelay(new CallbackRelay());
        vm.prank(alice);
        vm.expectRevert(CardSpender.NotVault.selector);
        program.spend(s);

        vault.setRelay(CallbackRelay(address(0)));
        vm.prank(alice);
        program.spend(s);
        assertEq(usd.balanceOf(pooledWallet), 4e6);
    }

    /// @dev `maxInput` may reach the uint128 bound: such a spend goes on to measure its input.
    function test_revert_spendFrom_maxInputAtTheUint128BoundIsMeasured() public {
        CardSpend memory s = _stableSpend(pooledWallet, 0, 1e6, "bound");
        vm.prank(router);
        vm.expectRevert(CardSpender.InsufficientInput.selector);
        program.spendFrom(address(usd), type(uint128).max, abi.encode(s));
    }

    function test_revert_privateSpend_amountAboveMaxInput() public {
        vm.prank(router);
        usd.transfer(address(program), 2e6);
        vm.prank(router);
        vm.expectRevert(CardSpender.InsufficientInput.selector);
        program.spendFrom(address(usd), 2e6, abi.encode(_stableSpend(pooledWallet, 0, 2e6 + 1, "above")));
    }

    /// @dev A registry answer that is not exactly one word is refused rather than read.
    function test_revert_registryAnswerNotOneWord() public {
        bytes memory call = abi.encodeCall(IAddressRegistry.resolveRecipient, (pooledWallet));
        vm.mockCall(ADDRESS_REGISTRY_ADDRESS, call, abi.encode(pooledWallet, uint256(0)));
        CardSpend memory s = _stableSpend(pooledWallet, 0, 1e6, "registry");
        vm.prank(alice);
        usd.approve(address(program), 1e6);
        vm.prank(alice);
        vm.expectRevert(CardSpender.UnresolvedRecipient.selector);
        program.spend(s);

        bytes memory short = abi.encode(pooledWallet);
        assembly ("memory-safe") {
            mstore(short, 31)
        }
        vm.mockCall(ADDRESS_REGISTRY_ADDRESS, call, short);
        vm.prank(alice);
        vm.expectRevert(CardSpender.UnresolvedRecipient.selector);
        program.spend(s);
    }

    /// @dev A registry word with bits above the address reverts without data, as abi.decode would.
    function test_revert_registryAnswerWithDirtyBits() public {
        vm.mockCall(
            ADDRESS_REGISTRY_ADDRESS,
            abi.encodeCall(IAddressRegistry.resolveRecipient, (pooledWallet)),
            abi.encode(uint256(uint160(pooledWallet)) | (1 << 160))
        );
        CardSpend memory s = _stableSpend(pooledWallet, 0, 1e6, "dirty");
        vm.prank(alice);
        usd.approve(address(program), 1e6);
        vm.prank(alice);
        vm.expectRevert(bytes(""));
        program.spend(s);
    }

    function _fundVault(address vault) internal {
        mock.setVault(vault, true);
        usd.mint(vault, 1000e6);
        VirtualAwareToken(LiteralReceiverVault(vault).earnShare()).mint(alice, 1000e6);
    }

    function _vaultSpend(address vault, uint256 amount) internal view returns (CardSpend memory s) {
        s = _stableSpend(pooledWallet, 0, amount, "vault");
        s.vault = vault;
        s.fromVault = amount;
    }

    function _approveShares(address vault, uint256 amount) internal {
        address share = LiteralReceiverVault(vault).earnShare();
        vm.prank(alice);
        VirtualAwareToken(share).approve(address(program), amount);
    }

    /// @dev Deploys through an external call, so `vm.expectRevert` checks this one construction and the test
    ///      goes on to the next case.
    function deployCardSpender(ICardProvider provider, address routerFactory) external returns (address) {
        return address(new CardSpender(provider, routerFactory));
    }
}
