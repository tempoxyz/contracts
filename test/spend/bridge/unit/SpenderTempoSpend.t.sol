// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

import { SpenderBase } from "bridge-spender/src/spenders/SpenderBase.sol";
import { IAccessControl } from "openzeppelin-contracts/access/IAccessControl.sol";
import { SafeTransferLib } from "solady/utils/SafeTransferLib.sol";
import { FeeConfig } from "../../../../src/interfaces/earn/EarnFeeTypes.sol";
import { StdPrecompiles } from "tempo-std/StdPrecompiles.sol";

import { ITempoEarnVault } from "../../../../src/interfaces/spend/ITempoEarnVault.sol";
import {
    Spend,
    SpenderTempoSpend,
    SpenderTempoSpendStorageLib
} from "../../../../src/spend/providers/bridge/SpenderTempoSpend.sol";
import { LiteralReceiverVault, VirtualAwareToken } from "../../core/harness/Mocks.sol";
import {
    AdjustableEarnVault,
    ApproveRevertingVault,
    FeeOnTransferToken,
    GasSinkShareVault,
    HostileShareVault,
    MockToken,
    PartialBurnEarnVault,
    SwitchingShareVault
} from "../harness/Mocks.sol";
import { isStandingOrNone } from "../harness/StandingApproval.sol";
import { TempoEnv } from "../harness/TempoEnv.sol";
import {
    ADDRESS_REGISTRY_ADDRESS,
    IAddressRegistry
} from "../../../../src/interfaces/external/tempo/IAddressRegistry.sol";

/// @notice The "TS" handler: `publicCall "PS"` through the program's Bridge clone.
contract SpenderTempoSpendTest is TempoEnv {
    address internal alice = makeAddr("alice");

    function setUp() public {
        _deployTempo();
        _mintUsd(alice, 1000e6);
        _depositEarn(alice, 500e6);
        vm.startPrank(alice);
        usd.approve(spender, type(uint256).max);
        earnShare.approve(spender, type(uint256).max);
        vm.stopPrank();
    }

    // ------------------------------------------------------------------
    // Spend
    // ------------------------------------------------------------------

    function test_spendStablecoin() public {
        uint256 before = usd.balanceOf(settlement);
        _spendAs(alice, _stable(40e6));
        assertEq(usd.balanceOf(settlement) - before, 40e6);
        assertEq(usd.balanceOf(alice), 460e6);
    }

    function test_spendFromEarnBurnsOnlyWhatIsNeeded() public {
        uint256 required = earnVault.previewWithdraw(100e6);
        uint256 sharesBefore = earnShare.balanceOf(alice);
        _spendAs(alice, _earn(100e6, 100e6, required * 2));
        assertEq(sharesBefore - earnShare.balanceOf(alice), required);
        assertEq(earnShare.balanceOf(spender), 0, "no residue in the clone");
    }

    function test_spendSplitsStablecoinAndEarn() public {
        uint256 stableBefore = usd.balanceOf(alice);
        _spendAs(alice, _earn(100e6, 60e6, earnVault.previewWithdraw(60e6)));
        assertEq(stableBefore - usd.balanceOf(alice), 40e6);
    }

    function test_spendOnlyToProgramDestinations() public {
        Spend memory s = _stable(1e6);
        s.destination = makeAddr("attacker");
        _expectRevert(
            alice, s, abi.encodeWithSelector(SpenderTempoSpend.DestinationNotAuthorized.selector, s.destination)
        );
    }

    /// @notice The clone never pays itself, even when governance lists its own address as a destination: the
    ///         funds would rest in the clone instead of reaching settlement.
    function test_spendRefusesTheCloneAsDestination() public {
        vm.prank(bridgeGovernor);
        bridgeFactory.updateSpenderDestination(SPENDER_ID, spender, true);
        Spend memory s = _stable(1e6);
        s.destination = spender;
        _expectRevert(alice, s, abi.encodeWithSelector(SpenderTempoSpend.DestinationNotAuthorized.selector, spender));
        assertEq(usd.balanceOf(spender), 0);
        assertEq(usd.balanceOf(alice), 500e6);
    }

    function test_spendBlockedWhenProgramPaused() public {
        vm.prank(bridgePauser);
        bridgeFactory.pause();
        _expectRevert(alice, _stable(1e6), abi.encodeWithSelector(SpenderBase.FactoryPaused.selector));
    }

    function test_spendRequiresAllowlistedVault() public {
        _bridgeGovernorCall(abi.encodePacked(PREFIX_TEMPO_SPEND, bytes2("UV"), uint8(0), address(earnVault)));
        _expectRevert(alice, _earn(10e6, 10e6, 0), abi.encodeWithSelector(SpenderTempoSpend.VaultNotAllowed.selector));
    }

    function test_spendCapsShareCost() public {
        uint256 required = earnVault.previewWithdraw(10e6);
        _expectRevert(
            alice,
            _earn(10e6, 10e6, required - 1),
            abi.encodeWithSelector(SpenderTempoSpend.ShareCostExceeded.selector, required, required - 1)
        );
    }

    /// @notice Earn shares redeem into the vault's own asset, so the spend must settle in it.
    function test_spendFromEarnSettlesInTheVaultAsset() public {
        Spend memory s = _earn(10e6, 10e6, 0);
        s.token = address(_createToken("Test USD", "TUSD"));
        _expectRevert(alice, s, abi.encodeWithSelector(SpenderTempoSpend.IncorrectAssetForVault.selector));
    }

    function test_spendRejectsVaultPortionAboveAmount() public {
        _expectRevert(alice, _earn(10e6, 11e6, 0), abi.encodeWithSelector(SpenderBase.InvalidAmount.selector));
    }

    function test_spendRejectsZeroAmount() public {
        _expectRevert(alice, _stable(0), abi.encodeWithSelector(SpenderBase.InvalidAmount.selector));
    }

    /// @dev The spend is read in place from calldata, with abi.decode's checks: data too short for the whole
    ///      tuple, or an address word with bits above 160, reverts without data.
    function test_spendRejectsMalformedData() public {
        bytes memory short = _psCall(_stable(1e6));
        assembly ("memory-safe") {
            mstore(short, sub(mload(short), 1))
        }
        vm.prank(alice);
        vm.expectRevert(bytes(""));
        _cloneCall(short);
        // The high byte of each address word (token, destination and vault), after the four prefix bytes.
        uint256[3] memory words = [uint256(1), 3, 4];
        for (uint256 i; i < words.length; ++i) {
            bytes memory dirty = _psCall(_stable(1e6));
            dirty[4 + words[i] * 32] = 0x01;
            vm.prank(alice);
            vm.expectRevert(bytes(""));
            _cloneCall(dirty);
        }
        uint256 before = usd.balanceOf(settlement);
        _spendAs(alice, _stable(1e6));
        assertEq(usd.balanceOf(settlement) - before, 1e6, "the well-formed spend still settles");
    }

    /// @notice Only TIP-20s settle, so a token with fees, callbacks or rebases is refused up front.
    function test_spendRejectsNonTip20Token() public {
        FeeOnTransferToken token = new FeeOnTransferToken();
        token.mint(alice, 100e6);
        vm.prank(alice);
        token.approve(spender, type(uint256).max);
        Spend memory s = _stable(10e6);
        s.token = address(token);
        _expectRevert(alice, s, abi.encodeWithSelector(SpenderTempoSpend.UnsupportedToken.selector, address(token)));
    }

    /// @notice A token that delivers less than it was asked to cannot settle a spend, even past the TIP-20 check.
    function test_spendRejectsFeeOnTransferToken() public {
        FeeOnTransferToken token = new FeeOnTransferToken();
        vm.mockCall(
            StdPrecompiles.TIP20_FACTORY_ADDRESS,
            abi.encodeWithSignature("isTIP20(address)", address(token)),
            abi.encode(true)
        );
        token.mint(alice, 100e6);
        vm.prank(alice);
        token.approve(spender, type(uint256).max);
        Spend memory s = _stable(10e6);
        s.token = address(token);
        _expectRevert(alice, s, abi.encodeWithSelector(SpenderBase.DestinationNotCredited.selector));
        assertEq(token.balanceOf(settlement), 0);
    }

    function test_spendEmitsTempoSpendExecuted() public {
        Spend memory s = _stable(40e6);
        vm.expectEmit(true, true, true, true, spender);
        emit SpenderTempoSpend.TempoSpendExecuted(s.ref, alice, settlement, address(usd), 40e6, 40e6, 0, 0);
        _spendAs(alice, s);
    }

    function test_splitSpendEmitsTempoSpendExecuted() public {
        uint256 shares = earnVault.previewWithdraw(60e6);
        Spend memory s = _earn(100e6, 60e6, shares);
        vm.expectEmit(true, true, true, true, spender);
        emit SpenderTempoSpend.TempoSpendExecuted(s.ref, alice, settlement, address(usd), 100e6, 40e6, 60e6, shares);
        _spendAs(alice, s);
    }

    /// @notice The clone keeps only its standing approval to the allowed vault, and no shares.
    function test_spendFromEarnLeavesOnlyTheStandingApproval() public {
        _spendAs(alice, _earn(100e6, 100e6, earnVault.previewWithdraw(100e6) * 2));
        assertTrue(isStandingOrNone(earnShare.allowance(spender, address(earnVault))), "clone -> vault");
        assertEq(earnShare.balanceOf(spender), 0, "clone holds no shares");
        assertEq(usd.balanceOf(spender), 0, "clone holds no stablecoin");
    }

    /// @notice Governance allowing a vault gives the clone a standing EarnShare approval to it, and
    ///         disallowing the vault clears it.
    function test_vaultAllowlistSetsAndClearsTheStandingApproval() public {
        assertEq(earnShare.allowance(spender, address(earnVault)), type(uint256).max, "set when allowed");
        _setVault(address(earnVault), false);
        assertEq(earnShare.allowance(spender, address(earnVault)), 0, "cleared when disallowed");
    }

    /// @notice A vault whose share refuses `approve` is still allowed and, above all, disallowed:
    ///         the allowlist write never depends on the vault.
    function test_vaultWhoseShareRefusesApprovalCanStillBeDisallowed() public {
        address vault = address(new ApproveRevertingVault());
        _setVault(vault, true);
        assertTrue(_vaultAllowed(vault), "allowed");
        _setVault(vault, false);
        assertFalse(_vaultAllowed(vault), "disallowed");
    }

    /// @notice A vault that answers `earnShare()` with a huge payload or burns all its gas, or reports a
    ///         share whose `approve` burns all its gas, cannot stop governance from disallowing it.
    function test_hostileVaultCannotBlockDisallow() public {
        HostileShareVault bomb = new HostileShareVault();
        _setVault(address(bomb), true);
        _setVault(address(bomb), false);
        assertFalse(_vaultAllowed(address(bomb)), "returndata bomb disallowed");

        bomb.setBurnGas(true);
        _setVault(address(bomb), true);
        _setVault(address(bomb), false);
        assertFalse(_vaultAllowed(address(bomb)), "gas sink disallowed");

        address sink = address(new GasSinkShareVault());
        _setVault(sink, true);
        _setVault(sink, false);
        assertFalse(_vaultAllowed(sink), "share gas sink disallowed");
    }

    /// @notice Disallowing a vault clears the approval on the share that was approved, even when the vault
    ///         now reverts or reports another share.
    function test_disallowClearsTheRecordedShareNotTheReportedOne() public {
        SwitchingShareVault vault = new SwitchingShareVault(address(earnShare));
        _setVault(address(vault), true);
        assertEq(earnShare.allowance(spender, address(vault)), type(uint256).max, "approved");

        vault.set(address(0), true);
        _setVault(address(vault), false);
        assertEq(earnShare.allowance(spender, address(vault)), 0, "cleared though earnShare reverts");

        _setVault(address(vault), true);
        vault.set(address(usd), false);
        _setVault(address(vault), true);
        assertEq(earnShare.allowance(spender, address(vault)), 0, "old share cleared on re-allow");
        _setVault(address(vault), false);
        assertEq(usd.allowance(spender, address(vault)), 0, "new share cleared on disallow");
    }

    /// @notice Re-allowing a still-allowed vault whose share changed moves the standing approval: the old share's
    ///         approval is cleared and the new share's set.
    function test_reallowingAVaultWhoseShareChangedMovesTheApproval() public {
        SwitchingShareVault vault = new SwitchingShareVault(address(earnShare));
        _setVault(address(vault), true);
        assertEq(earnShare.allowance(spender, address(vault)), type(uint256).max, "approved");
        vault.set(address(usd), false);
        _setVault(address(vault), true);
        assertEq(earnShare.allowance(spender, address(vault)), 0, "old share cleared");
        assertEq(usd.allowance(spender, address(vault)), type(uint256).max, "new share approved");
    }

    /// @notice A spend from a vault whose share changed since governance allowed it approves the new share and
    ///         clears the old share's approval, so no approval outlives the share it was recorded for.
    function test_spendFromAVaultWhoseShareChangedClearsTheOldApproval() public {
        MockToken oldShare = new MockToken("Old EarnShare", "oES");
        MockToken newShare = new MockToken("New EarnShare", "nES");
        AdjustableEarnVault vault = new AdjustableEarnVault(address(usd), address(oldShare));
        _mintUsd(address(vault), 100e6);
        _setVault(address(vault), true);
        assertEq(oldShare.allowance(spender, address(vault)), type(uint256).max, "approved when allowed");
        vault.set(address(newShare), 0);
        newShare.mint(alice, 100e6);
        vm.prank(alice);
        newShare.approve(spender, type(uint256).max);

        Spend memory s = _earn(10e6, 10e6, 0);
        s.vault = address(vault);
        _spendAs(alice, s);
        assertEq(oldShare.allowance(spender, address(vault)), 0, "old share cleared");
        assertGt(newShare.allowance(spender, address(vault)), type(uint128).max, "new share standing");
        assertEq(newShare.balanceOf(alice), 80e6, "payer paid the cost in the new share");
    }

    /// @notice A standing allowance that exactly covers the share cost is used as it is: the spend approves
    ///         nothing more.
    function test_spendWithAnAllowanceExactlyAtTheCostApprovesNothing() public {
        uint256 required = earnVault.previewWithdraw(100e6);
        vm.prank(spender);
        earnShare.approve(address(earnVault), required);
        _spendAs(alice, _earn(100e6, 100e6, required));
        assertEq(earnShare.allowance(spender, address(earnVault)), 0);
    }

    /// @notice Another handler that clears the approval (as TF does) only makes the next spend set it again.
    function test_spendRestoresAStandingApprovalAnotherHandlerCleared() public {
        vm.prank(spender);
        earnShare.approve(address(earnVault), 0);
        _spendAs(alice, _earn(100e6, 100e6, earnVault.previewWithdraw(100e6) * 2));
        assertEq(earnShare.allowance(spender, address(earnVault)), type(uint256).max);
        assertEq(earnShare.balanceOf(spender), 0, "clone holds no shares");
    }

    /// @notice A vault that burns fewer shares than it quoted leaves the difference with the payer,
    ///         not the clone.
    function test_spendReturnsSharesTheVaultDidNotBurn() public {
        PartialBurnEarnVault vault = new PartialBurnEarnVault(address(usd), 9000);
        _mintUsd(address(vault), 100e6);
        _setVault(address(vault), true);
        MockToken share = vault.SHARE();
        share.mint(alice, 500e6);
        vm.prank(alice);
        share.approve(spender, type(uint256).max);

        uint256 quoted = vault.previewWithdraw(50e6);
        uint256 burned = quoted * 9000 / 10_000;
        uint256 before = usd.balanceOf(settlement);
        Spend memory s = _earn(50e6, 50e6, quoted);
        s.vault = address(vault);
        vm.expectEmit(true, true, true, true, spender);
        emit SpenderTempoSpend.TempoSpendExecuted(s.ref, alice, settlement, address(usd), 50e6, 0, 50e6, burned);
        _spendAs(alice, s);

        assertEq(usd.balanceOf(settlement) - before, 50e6, "destination paid");
        assertEq(500e6 - share.balanceOf(alice), burned, "payer charged only the burn");
        assertEq(share.balanceOf(spender), 0, "clone holds no shares");
        assertTrue(isStandingOrNone(share.allowance(spender, address(vault))), "clone -> vault");
    }

    /// @notice With Tempo Earn's fees accruing over time, a spend still pays exactly the amount
    ///         and burns the shares previewed at execution, within `maxShares`.
    function test_spendFromEarnWithFeesAccrued() public {
        address feeRecipient = makeAddr("earn.fee-recipient");
        FeeConfig memory fees;
        fees.fixedFeeCount = 1;
        fees.fixedFees[0].account = feeRecipient;
        fees.fixedFees[0].rateBps = 1000;
        earnVault.setFeeConfig(fees);
        uint256 supplyBefore = earnShare.totalSupply();
        vm.warp(block.timestamp + 90 days);
        _accrueYield(200);

        uint256 required = earnVault.previewWithdraw(100e6);
        uint256 sharesBefore = earnShare.balanceOf(alice);
        uint256 before = usd.balanceOf(settlement);
        _spendAs(alice, _earn(100e6, 100e6, required));

        assertEq(usd.balanceOf(settlement) - before, 100e6, "destination paid");
        assertEq(sharesBefore - earnShare.balanceOf(alice), required, "burned the preview");
        assertGt(earnShare.totalSupply() + required, supplyBefore, "fee shares minted");
        assertEq(earnShare.balanceOf(spender), 0, "clone holds no shares");
    }

    // ------------------------------------------------------------------
    // Fuzz
    // ------------------------------------------------------------------

    /// @notice Any amount, split any way between stablecoin and Earn, pays the destination exactly
    ///         and leaves nothing in the clone.
    function testFuzz_spendSplit(uint256 amount, uint256 fromVault) public {
        amount = bound(amount, 1, 400e6);
        fromVault = bound(fromVault, 0, amount);
        uint256 maxShares = fromVault == 0 ? 0 : earnVault.previewWithdraw(fromVault);
        uint256 stableBefore = usd.balanceOf(alice);
        uint256 sharesBefore = earnShare.balanceOf(alice);
        uint256 before = usd.balanceOf(settlement);

        _spendAs(alice, _earn(amount, fromVault, maxShares));

        assertEq(usd.balanceOf(settlement) - before, amount, "destination paid");
        assertEq(stableBefore - usd.balanceOf(alice), amount - fromVault, "stablecoin part");
        assertLe(sharesBefore - earnShare.balanceOf(alice), maxShares, "share cost");
        _assertCloneEmpty();
    }

    /// @notice After any yield and time, an Earn spend pays exactly the amount and burns no more
    ///         than the shares quoted for it.
    function testFuzz_spendFromEarnAfterYield(uint256 amount, uint256 yieldBps, uint256 elapsed) public {
        yieldBps = bound(yieldBps, 0, 5000);
        elapsed = bound(elapsed, 0, 730 days);
        vm.warp(block.timestamp + elapsed);
        _accrueYield(yieldBps);
        amount = bound(amount, 1, _shareValue(earnShare.balanceOf(alice)));
        uint256 maxShares = earnVault.previewWithdraw(amount);
        uint256 sharesBefore = earnShare.balanceOf(alice);
        uint256 before = usd.balanceOf(settlement);

        _spendAs(alice, _earn(amount, amount, maxShares));

        assertEq(usd.balanceOf(settlement) - before, amount, "destination paid");
        assertLe(sharesBefore - earnShare.balanceOf(alice), maxShares, "share cost");
        _assertCloneEmpty();
    }

    /// @notice With Tempo Earn's fees at any rate, after any yield and time, an Earn spend pays
    ///         exactly the amount and burns exactly the shares quoted for it in the same block.
    function testFuzz_spendFromEarnWithFees(uint256 amount, uint256 feeBps, uint256 yieldBps, uint256 elapsed) public {
        FeeConfig memory fees;
        fees.fixedFeeCount = 1;
        fees.fixedFees[0].account = makeAddr("earn.fee-recipient");
        fees.fixedFees[0].rateBps = uint16(bound(feeBps, 1, 3000));
        earnVault.setFeeConfig(fees);
        vm.warp(block.timestamp + bound(elapsed, 0, 730 days));
        _accrueYield(bound(yieldBps, 0, 5000));
        amount = bound(amount, 1, _shareValue(earnShare.balanceOf(alice)));
        uint256 required = earnVault.previewWithdraw(amount);
        uint256 sharesBefore = earnShare.balanceOf(alice);
        uint256 before = usd.balanceOf(settlement);

        _spendAs(alice, _earn(amount, amount, required));

        assertEq(usd.balanceOf(settlement) - before, amount, "destination paid");
        assertEq(sharesBefore - earnShare.balanceOf(alice), required, "burned the quote");
        _assertCloneEmpty();
    }

    function test_spendBoundToItsProgram() public {
        Spend memory s = _stable(1e6);
        s.spenderId = keccak256("another.program");
        _expectRevert(alice, s, abi.encodeWithSelector(SpenderTempoSpend.WrongProgram.selector, s.spenderId));
    }

    /// @notice A manager can register another ID on the clone, with its own destinations. Only the
    ///         ID the clone was created for can spend.
    function test_spendRejectsAnotherIdOnTheSameClone() public {
        bytes32 aliasId = keccak256("alias");
        address attacker = makeAddr("attacker");
        address[] memory destinations = new address[](1);
        destinations[0] = attacker;
        vm.prank(bridgeManager);
        bridgeFactory.createSpenderWithExistingContract(aliasId, destinations, spender);

        Spend memory s = _stable(1e6);
        s.spenderId = aliasId;
        s.destination = attacker;
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(SpenderTempoSpend.WrongProgram.selector, aliasId));
        _cloneCall(_psCall(s));
        assertEq(usd.balanceOf(attacker), 0);
    }

    /// @notice The clone pays only from the caller. Nobody can spend another account's approval.
    function test_spendPaidByCallerOnly() public {
        address bob = makeAddr("bob");
        uint256 aliceBefore = usd.balanceOf(alice);
        _expectRevert(bob, _stable(1e6), abi.encodeWithSelector(SafeTransferLib.TransferFromFailed.selector));
        assertEq(usd.balanceOf(alice), aliceBefore);
    }

    // ------------------------------------------------------------------
    // Other entrypoints
    // ------------------------------------------------------------------

    function test_pullPipelineIsDisabled() public {
        bytes memory data = abi.encodePacked(PREFIX_TEMPO_SPEND, alice, address(usd), uint256(1e6));
        vm.prank(bridgeDebitor);
        vm.expectRevert(SpenderTempoSpend.PipelineDisabled.selector);
        bridgeFactory.transferToDestination(SPENDER_ID, settlement, data);
    }

    function test_onlySpendIsPublic() public {
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(SpenderBase.PrefixUnknown.selector, bytes2("RF")));
        _cloneCall(abi.encodePacked(PREFIX_TEMPO_SPEND, bytes2("RF"), alice));
    }

    function test_availableBalance() public {
        uint256 stable = usd.balanceOf(alice);
        assertEq(
            bridgeFactory.availableBalance(SPENDER_ID, abi.encodePacked(PREFIX_TEMPO_SPEND, alice, address(usd))),
            stable
        );
    }

    function test_availableBalanceIncludesAllowedVault() public {
        uint256 total = bridgeFactory.availableBalance(
            SPENDER_ID, abi.encodePacked(PREFIX_TEMPO_SPEND, alice, address(usd), address(earnVault))
        );
        assertEq(total, usd.balanceOf(alice) + _shareValue(earnShare.balanceOf(alice)));
    }

    /// @notice A vault whose asset is not `token` adds nothing to the stablecoin balance.
    function test_availableBalanceSkipsVaultInAnotherToken() public {
        MockToken other = new MockToken("Test USD", "TUSD");
        other.mint(alice, 7e6);
        assertEq(_available(address(other), address(earnVault)), 7e6);
    }

    /// @notice A vault the program has not allowed adds nothing to the stablecoin balance.
    function test_availableBalanceSkipsDisallowedVault() public {
        _setVault(address(earnVault), false);
        assertEq(_available(address(usd), address(earnVault)), usd.balanceOf(alice));
    }

    /// @notice A vault whose engine cannot preview a redemption adds nothing.
    function test_availableBalanceSkipsVaultWhosePreviewReverts() public {
        vm.mockCallRevert(
            address(earnVault), abi.encodeWithSelector(ITempoEarnVault.previewRedeem.selector), "engine paused"
        );
        assertEq(_available(address(usd), address(earnVault)), usd.balanceOf(alice));
    }

    /// @notice A vault that cannot report its asset or share adds nothing instead of reverting.
    function test_availableBalanceSkipsVaultWhoseGettersRevert() public {
        uint256 stable = usd.balanceOf(alice);
        vm.mockCallRevert(address(earnShare), abi.encodeWithSelector(earnShare.balanceOf.selector), "broken");
        assertEq(_available(address(usd), address(earnVault)), stable, "share balance reverts");
        vm.mockCallRevert(address(earnVault), abi.encodeCall(ITempoEarnVault.earnShare, ()), "migrating");
        assertEq(_available(address(usd), address(earnVault)), stable, "share reverts");
        vm.mockCallRevert(address(earnVault), abi.encodeCall(ITempoEarnVault.asset, ()), "paused");
        assertEq(_available(address(usd), address(earnVault)), stable, "asset reverts");
    }

    /// @notice A holder without shares adds nothing, whatever the vault would preview for none.
    function test_availableBalanceSkipsAHolderWithoutShares() public {
        address bob = makeAddr("bob");
        _mintUsd(bob, 3e6);
        vm.mockCall(address(earnVault), abi.encodeCall(ITempoEarnVault.previewRedeem, (0)), abi.encode(uint256(7e6)));
        assertEq(
            bridgeFactory.availableBalance(
                SPENDER_ID, abi.encodePacked(PREFIX_TEMPO_SPEND, bob, address(usd), address(earnVault))
            ),
            3e6
        );
    }

    /// @notice An EarnShare word with bits above the address adds nothing, even when its low bits are the real share.
    function test_availableBalanceSkipsADirtyShareWord() public {
        vm.mockCall(
            address(earnVault),
            abi.encodeCall(ITempoEarnVault.earnShare, ()),
            abi.encode(uint256(uint160(address(earnShare))) | (1 << 160))
        );
        assertEq(_available(address(usd), address(earnVault)), usd.balanceOf(alice));
    }

    /// @notice An allowed vault address without code adds nothing instead of reverting.
    function test_availableBalanceSkipsVaultWithoutCode() public {
        address empty = makeAddr("no-code-vault");
        _setVault(empty, true);
        assertEq(_available(address(usd), empty), usd.balanceOf(alice));
    }

    /// @notice A vault that returns nothing, a short reply, or a non-address word adds nothing.
    function test_availableBalanceSkipsVaultWithMalformedReplies() public {
        uint256 stable = usd.balanceOf(alice);
        vm.mockCall(address(earnVault), abi.encodeCall(ITempoEarnVault.asset, ()), "");
        assertEq(_available(address(usd), address(earnVault)), stable, "empty asset reply");
        vm.mockCall(address(earnVault), abi.encodeCall(ITempoEarnVault.asset, ()), hex"0102");
        assertEq(_available(address(usd), address(earnVault)), stable, "short asset reply");
        vm.clearMockedCalls();
        vm.mockCall(address(earnVault), abi.encodeCall(ITempoEarnVault.earnShare, ()), abi.encode(type(uint256).max));
        assertEq(_available(address(usd), address(earnVault)), stable, "share is not an address");
        vm.clearMockedCalls();
        vm.mockCall(address(earnVault), abi.encodeWithSelector(ITempoEarnVault.previewRedeem.selector), "");
        assertEq(_available(address(usd), address(earnVault)), stable, "empty preview reply");
    }

    function test_strictPullPipelineIsDisabled() public {
        bytes memory data = abi.encodePacked(PREFIX_TEMPO_SPEND, alice, address(usd), uint256(1e6));
        vm.prank(bridgeDebitor);
        vm.expectRevert(SpenderTempoSpend.PipelineDisabled.selector);
        bridgeFactory.transferToDestinationStrict(SPENDER_ID, settlement, data);
    }

    function test_availableBalanceRejectsBadLength() public {
        vm.expectRevert(SpenderBase.DataIncorrectLength.selector);
        bridgeFactory.availableBalance(SPENDER_ID, abi.encodePacked(PREFIX_TEMPO_SPEND, alice, bytes19(0)));
    }

    function test_governorCallRequiresGovernance() public {
        bytes memory data = abi.encodePacked(PREFIX_TEMPO_SPEND, bytes2("UV"), uint8(1), alice);
        bytes32 role = bridgeFactory.GOVERNANCE_ROLE();
        address[2] memory callers = [alice, bridgeManager];
        for (uint256 i; i < callers.length; ++i) {
            vm.prank(callers[i]);
            vm.expectRevert(
                abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, callers[i], role)
            );
            bridgeFactory.governorCall(SPENDER_ID, data);
        }
        assertFalse(_vaultAllowed(alice));
    }

    /// @notice The manager cannot allow a vault: a vault decides where redeemed value goes, so it
    ///         is as strong as a destination, which only governance adds.
    function test_managerCannotAllowAVault() public {
        vm.prank(bridgeManager);
        vm.expectRevert(bytes("This contract does not support manager calls"));
        bridgeFactory.managerCall(SPENDER_ID, abi.encodePacked(PREFIX_TEMPO_SPEND, bytes2("UV"), uint8(1), alice));
        assertFalse(_vaultAllowed(alice));
    }

    function test_governorCallRejectsUnknownAction() public {
        vm.prank(bridgeGovernor);
        vm.expectRevert(abi.encodeWithSelector(SpenderBase.PrefixUnknown.selector, bytes2("XV")));
        bridgeFactory.governorCall(
            SPENDER_ID, abi.encodePacked(PREFIX_TEMPO_SPEND, bytes2("XV"), uint8(1), address(earnVault))
        );
    }

    function test_governorCallRejectsBadLength() public {
        vm.prank(bridgeGovernor);
        vm.expectRevert(SpenderBase.DataIncorrectLength.selector);
        bridgeFactory.governorCall(SPENDER_ID, abi.encodePacked(PREFIX_TEMPO_SPEND, bytes2("UV"), uint8(1)));
    }

    function test_governorCallRejectsZeroVault() public {
        vm.prank(bridgeGovernor);
        vm.expectRevert(SpenderTempoSpend.InvalidVault.selector);
        bridgeFactory.governorCall(SPENDER_ID, abi.encodePacked(PREFIX_TEMPO_SPEND, bytes2("UV"), uint8(1), address(0)));
        assertFalse(_vaultAllowed(address(0)));
    }

    function test_governorCallRejectsNonBooleanFlag() public {
        vm.prank(bridgeGovernor);
        vm.expectRevert(SpenderTempoSpend.ExpectedBooleanByte.selector);
        bridgeFactory.governorCall(
            SPENDER_ID, abi.encodePacked(PREFIX_TEMPO_SPEND, bytes2("UV"), uint8(2), address(earnVault))
        );
        assertTrue(_vaultAllowed(address(earnVault)), "allowlist unchanged");
    }

    /// @notice "UV" emits the vault and its new status from the clone, both ways.
    function test_governorCallEmitsSpendVaultUpdated() public {
        address vault = makeAddr("vault");
        vm.expectEmit(true, true, true, true, spender);
        emit SpenderTempoSpend.SpendVaultUpdated(vault, true);
        _setVault(vault, true);
        assertTrue(_vaultAllowed(vault));

        vm.expectEmit(true, true, true, true, spender);
        emit SpenderTempoSpend.SpendVaultUpdated(vault, false);
        _setVault(vault, false);
        assertFalse(_vaultAllowed(vault));
    }

    function test_publicGetCallRejectsUnknownQuery() public {
        vm.expectRevert(abi.encodeWithSelector(SpenderBase.PrefixUnknown.selector, bytes2("GX")));
        _cloneGet(abi.encodePacked(PREFIX_TEMPO_SPEND, bytes2("GX"), address(earnVault)));
    }

    function test_publicGetCallRejectsBadLength() public {
        vm.expectRevert(SpenderBase.DataIncorrectLength.selector);
        _cloneGet(abi.encodePacked(PREFIX_TEMPO_SPEND, bytes2("GV"), bytes19(0)));
    }

    function test_storageSlotIsErc7201() public pure {
        bytes32 expected =
            keccak256(abi.encode(uint256(keccak256("tempo.spend.SpenderTempoSpend")) - 1)) & ~bytes32(uint256(0xff));
        assertEq(SpenderTempoSpendStorageLib.SLOT, expected);
    }

    // ------------------------------------------------------------------
    // Virtual destinations (TIP-1022)
    // ------------------------------------------------------------------

    /// @notice A virtual destination is credited through its master: "TS" checks the master's balance, and
    ///         redeems Earn shares to the clone first, since Earn's engines check the literal receiver.
    function test_spendToAVirtualDestination() public {
        address virtualTo = address(uint160(0x12345678fDFDfDFdFDfdFdfdFDFd000000000001));
        address master = makeAddr("virtual.master");
        VirtualAwareToken vusd = _virtualToken(virtualTo, master);
        LiteralReceiverVault vault = new LiteralReceiverVault(address(vusd));
        VirtualAwareToken share = VirtualAwareToken(vault.earnShare());
        vusd.mint(address(vault), 100e6);
        vusd.mint(alice, 100e6);
        share.mint(alice, 100e6);
        _setVault(address(vault), true);
        vm.startPrank(alice);
        vusd.approve(spender, type(uint256).max);
        share.approve(spender, type(uint256).max);
        vm.stopPrank();

        Spend memory s = _stable(10e6);
        s.token = address(vusd);
        s.destination = virtualTo;
        s.vault = address(vault);
        s.fromVault = 6e6;
        _spendAs(alice, s);

        assertEq(vusd.balanceOf(master), 10e6, "the master was credited");
        assertEq(share.balanceOf(alice), 100e6 - 12e6, "burned only the cost");
        assertEq(vusd.balanceOf(spender), 0, "nothing left in the clone");
        assertEq(share.balanceOf(spender), 0);
    }

    /// @notice A vault crediting the clone less than the spend for a virtual destination is refused, even when the
    ///         clone holds enough of the token to cover the gap.
    function test_spendToAVirtualDestinationRefusesAShortRedemption() public {
        address virtualTo = address(uint160(0x12345678FdfdFDfdfdFdfDfdFDfD000000000003));
        address master = makeAddr("virtual.short-master");
        VirtualAwareToken vusd = _virtualToken(virtualTo, master);
        MockToken share = new MockToken("Adjustable EarnShare", "aES");
        AdjustableEarnVault vault = new AdjustableEarnVault(address(vusd), address(share));
        vusd.mint(address(vault), 100e6);
        vusd.mint(alice, 100e6);
        share.mint(alice, 100e6);
        _setVault(address(vault), true);
        vault.set(address(share), 1);
        vusd.mint(spender, 1);
        vm.startPrank(alice);
        vusd.approve(spender, type(uint256).max);
        share.approve(spender, type(uint256).max);
        vm.stopPrank();

        Spend memory s = _stable(10e6);
        s.token = address(vusd);
        s.destination = virtualTo;
        s.vault = address(vault);
        s.fromVault = 6e6;
        _expectRevert(alice, s, abi.encodeWithSelector(SpenderBase.DestinationNotCredited.selector));
        assertEq(vusd.balanceOf(master), 0);
    }

    /// @notice Allowing a master does not allow its virtual addresses: a master may hand them out as separate
    ///         deposit accounts, so only the literal destination on the allowlist is paid.
    function test_spendToAVirtualDestinationOfAnAllowedMasterReverts() public {
        address virtualTo = address(uint160(0x12345678fdfDfdFdfDFdfdfdFDfD000000000002));
        address master = makeAddr("virtual.allowed-master");
        vm.mockCall(
            ADDRESS_REGISTRY_ADDRESS, abi.encodeCall(IAddressRegistry.resolveRecipient, (virtualTo)), abi.encode(master)
        );
        vm.prank(bridgeGovernor);
        bridgeFactory.updateSpenderDestination(SPENDER_ID, master, true);
        Spend memory s = _stable(1e6);
        s.destination = virtualTo;
        _expectRevert(alice, s, abi.encodeWithSelector(SpenderTempoSpend.DestinationNotAuthorized.selector, virtualTo));
    }

    /// @notice A vault that takes more than the quote, from shares the clone held under its standing approval, is
    ///         refused.
    function test_spendRefusesAVaultTakingMoreThanTheQuote() public {
        OverPullingEarnVault vault = new OverPullingEarnVault(address(usd));
        _mintUsd(address(vault), 100e6);
        _setVault(address(vault), true);
        MockToken share = vault.SHARE();
        share.mint(alice, 100e6);
        share.mint(spender, 5e6);
        vm.prank(alice);
        share.approve(spender, type(uint256).max);
        Spend memory s = _earn(10e6, 10e6, 0);
        s.vault = address(vault);
        _expectRevert(alice, s, abi.encodeWithSelector(SpenderTempoSpend.ShareCostExceeded.selector, 21e6, 20e6));
    }

    /// @notice A vault that burns more shares than it reports cannot make the clone refund shares it held before:
    ///         the refund and the reported burn are measured from the clone's balance.
    function test_spendMeasuresTheBurnNotTheVaultReport() public {
        UnderReportingEarnVault vault = new UnderReportingEarnVault(address(usd));
        _mintUsd(address(vault), 100e6);
        _setVault(address(vault), true);
        MockToken share = vault.SHARE();
        share.mint(alice, 100e6);
        share.mint(spender, 5e6);
        vm.prank(alice);
        share.approve(spender, type(uint256).max);

        Spend memory s = _earn(10e6, 10e6, 0);
        s.vault = address(vault);
        vm.expectEmit(true, true, true, true, spender);
        emit SpenderTempoSpend.TempoSpendExecuted(s.ref, alice, settlement, address(usd), 10e6, 0, 10e6, 20e6);
        _spendAs(alice, s);
        assertEq(share.balanceOf(alice), 80e6, "payer charged the quote and refunded nothing");
        assertEq(share.balanceOf(spender), 5e6, "the clone's own shares untouched");
    }

    // ------------------------------------------------------------------
    // Helpers
    // ------------------------------------------------------------------

    function _stable(uint256 amount) internal view returns (Spend memory) {
        return Spend({
            spenderId: SPENDER_ID,
            token: address(usd),
            amount: amount,
            destination: settlement,
            vault: address(0),
            fromVault: 0,
            maxShares: 0,
            ref: keccak256(abi.encode("card.auth", amount))
        });
    }

    function _earn(uint256 amount, uint256 fromVault, uint256 maxShares) internal view returns (Spend memory s) {
        s = _stable(amount);
        s.vault = address(earnVault);
        s.fromVault = fromVault;
        s.maxShares = maxShares;
    }

    /// @dev A virtual-aware stand-in for a TIP-20, with `virtualTo` resolving to `master` and allowed as a destination.
    function _virtualToken(address virtualTo, address master) internal returns (VirtualAwareToken vusd) {
        vm.mockCall(
            ADDRESS_REGISTRY_ADDRESS, abi.encodeCall(IAddressRegistry.resolveRecipient, (virtualTo)), abi.encode(master)
        );
        vusd = new VirtualAwareToken("VUSD");
        vm.mockCall(
            StdPrecompiles.TIP20_FACTORY_ADDRESS,
            abi.encodeWithSignature("isTIP20(address)", address(vusd)),
            abi.encode(true)
        );
        vm.prank(bridgeGovernor);
        bridgeFactory.updateSpenderDestination(SPENDER_ID, virtualTo, true);
    }

    function _setVault(address vault, bool allowed) internal {
        _bridgeGovernorCall(abi.encodePacked(PREFIX_TEMPO_SPEND, bytes2("UV"), allowed ? uint8(1) : uint8(0), vault));
    }

    function _vaultAllowed(address vault) internal returns (bool) {
        return abi.decode(_cloneGet(abi.encodePacked(PREFIX_TEMPO_SPEND, bytes2("GV"), vault)), (bool));
    }

    function _available(address token, address vault) internal returns (uint256) {
        return bridgeFactory.availableBalance(SPENDER_ID, abi.encodePacked(PREFIX_TEMPO_SPEND, alice, token, vault));
    }

    function _assertCloneEmpty() internal view {
        assertEq(usd.balanceOf(spender), 0, "clone holds no stablecoin");
        assertEq(earnShare.balanceOf(spender), 0, "clone holds no shares");
        assertTrue(isStandingOrNone(earnShare.allowance(spender, address(earnVault))), "clone -> vault");
    }

    function _spendAs(address payer, Spend memory s) internal {
        vm.prank(payer);
        _cloneCall(_psCall(s));
    }

    function _expectRevert(address payer, Spend memory s, bytes memory err) internal {
        vm.prank(payer);
        vm.expectRevert(err);
        _cloneCall(_psCall(s));
    }
}

/// @notice Burns the full quote but reports half of it burnt.
contract UnderReportingEarnVault is ITempoEarnVault {
    address public immutable override asset;
    MockToken public immutable SHARE;

    constructor(address asset_) {
        asset = asset_;
        SHARE = new MockToken("Under-reported EarnShare", "uES");
    }

    function earnShare() external view override returns (address) {
        return address(SHARE);
    }

    function previewWithdraw(uint256 assets) public pure override returns (uint256) {
        return assets * 2;
    }

    function previewRedeem(uint256 earnShares) external pure override returns (uint256) {
        return earnShares / 2;
    }

    function withdrawExact(uint256 assets, address receiver, uint256 maxEarnShares)
        external
        override
        returns (uint256)
    {
        uint256 cost = previewWithdraw(assets);
        require(cost <= maxEarnShares, "max shares");
        SHARE.transferFrom(msg.sender, address(0xdead), cost);
        SafeTransferLib.safeTransfer(asset, receiver, assets);
        return cost / 2;
    }
}

/// @notice Burns one share unit (1e6) more than its quote and ignores the cap.
contract OverPullingEarnVault is ITempoEarnVault {
    address public immutable override asset;
    MockToken public immutable SHARE;

    constructor(address asset_) {
        asset = asset_;
        SHARE = new MockToken("Over-pulled EarnShare", "oES");
    }

    function earnShare() external view override returns (address) {
        return address(SHARE);
    }

    function previewWithdraw(uint256 assets) public pure override returns (uint256) {
        return assets * 2;
    }

    function previewRedeem(uint256 earnShares) external pure override returns (uint256) {
        return earnShares / 2;
    }

    function withdrawExact(uint256 assets, address receiver, uint256) external override returns (uint256 burned) {
        burned = previewWithdraw(assets) + 1e6;
        SHARE.transferFrom(msg.sender, address(0xdead), burned);
        SafeTransferLib.safeTransfer(asset, receiver, assets);
    }
}
