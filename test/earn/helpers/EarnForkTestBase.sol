// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

import { Test } from "forge-std/Test.sol";
import { StdPrecompiles } from "tempo-std/StdPrecompiles.sol";
import { ITIP403Registry } from "tempo-std/interfaces/ITIP403Registry.sol";
import { ITIP20Token } from "tempo-std/interfaces/ITIP20.sol";
import { IEarnFees } from "../../../src/interfaces/earn/IEarnFees.sol";
import { IEarnVault } from "../../../src/interfaces/earn/IEarnVault.sol";

/// @dev The token calls the fork tests make on assets, EarnShare, and venue shares.
interface IForkToken {
    function approve(address spender, uint256 value) external returns (bool);
    function balanceOf(address account) external view returns (uint256);
    function decimals() external view returns (uint8);
}

/// @dev Tempo mainnet (chain 4217) addresses the engine fork tests run against. Venues are named only by
///      protocol; the EarnVaults are live deployments that each test drives from a fresh account on a fork.
library MainnetEarn {
    uint256 internal constant CHAIN_ID = 4217;
    address internal constant OUSD = 0x20c0000000000000000000006a37DA5C996874BE;
    /// @dev An ISSUER_ROLE holder, which the fork impersonates to fund the test accounts.
    address internal constant OUSD_ISSUER = 0x5176DfCab18fF5519Bc1CfA4C6Ef2d8008371d5f;
    address internal constant USDCE = 0x20C000000000000000000000b9537d11c60E8b50;
    address internal constant USDCE_ISSUER = 0x8c76e2F6C5ceDA9AA7772e7efF30280226c44392;
}

/// @notice Selects a Tempo mainnet fork and funds and admits fresh accounts on it. Without a fork every
///         test skips, so the ordinary suites are unaffected.
/// @dev Set FORK_URL (or pass --fork-url) and run under mainnet's active hardfork, read from
///      `tempo_forkSchedule`: TIP-20 tokens and TIP-403 policies are precompiles that the plain EVM lacks.
abstract contract EarnForkTestBase is Test {
    bool internal forked;

    modifier onlyFork() {
        if (!forked) vm.skip(true);
        _;
    }

    /// @return Whether a Tempo mainnet fork is selected: the one Forge was started on, or FORK_URL's at
    ///         FORK_BLOCK (the latest block when unset).
    function _selectMainnetFork() internal returns (bool) {
        // Read through the cheatcode: the compiler may reuse an earlier `block.chainid` across the fork switch.
        if (vm.getChainId() != MainnetEarn.CHAIN_ID) {
            // A fork of another network would otherwise skip every test and pass.
            try vm.activeFork() returns (uint256) {
                revert("fork is not Tempo mainnet");
            } catch { }
            string memory url = vm.envOr("FORK_URL", string(""));
            if (bytes(url).length == 0) return false;
            uint256 blockNumber = vm.envOr("FORK_BLOCK", uint256(0));
            if (blockNumber == 0) vm.createSelectFork(url);
            else vm.createSelectFork(url, blockNumber);
            require(vm.getChainId() == MainnetEarn.CHAIN_ID, "FORK_URL is not Tempo mainnet");
        }
        return true;
    }

    /// @dev Mints `amount` of an issued stablecoin to `to` as its issuer, after admitting `to`.
    function _fund(address token, address to, uint256 amount) internal {
        address issuer;
        if (token == MainnetEarn.OUSD) issuer = MainnetEarn.OUSD_ISSUER;
        else if (token == MainnetEarn.USDCE) issuer = MainnetEarn.USDCE_ISSUER;
        else revert("no issuer recorded for this asset");
        ITIP20Token tip20 = ITIP20Token(token);
        require(tip20.hasRole(issuer, tip20.ISSUER_ROLE()), "recorded issuer lost ISSUER_ROLE");
        _admit(token, to);
        vm.prank(issuer);
        tip20.mint(to, amount);
    }

    /// @dev Lets `account` send and receive `token` under its TIP-403 policy, as the policy admin would.
    ///      Tokens outside the TIP-20 range carry no policy.
    function _admit(address token, address account) internal {
        if (!_isTip20(token)) return;
        uint64 policyId = ITIP20Token(token).transferPolicyId();
        ITIP403Registry registry = StdPrecompiles.TIP403_REGISTRY;
        if (registry.isAuthorized(policyId, account)) return;
        (ITIP403Registry.PolicyType policyType, address admin) = registry.policyData(policyId);
        vm.prank(admin);
        if (policyType == ITIP403Registry.PolicyType.WHITELIST) {
            registry.modifyPolicyWhitelist(policyId, account, true);
        } else if (policyType == ITIP403Registry.PolicyType.BLACKLIST) {
            registry.modifyPolicyBlacklist(policyId, account, false);
        } else {
            revert("compound policy: admit the account by hand");
        }
        require(registry.isAuthorized(policyId, account), "account still unauthorized");
    }

    /// @dev Lifts the operator's deposit pause and managed-assets limit, which are switches on the vault,
    ///      not properties of the engine and venue under test.
    function _openDeposits(IEarnVault vault, uint256 assets) internal {
        address operator = vault.operator();
        if (vault.depositsPaused()) {
            vm.prank(operator);
            vault.setDepositsPaused(false);
        }
        if (vault.maxManagedAssets() != 0 && vault.remainingDepositCapacity() < assets) {
            vm.prank(operator);
            vault.setMaxManagedAssets(0);
        }
    }

    function _isTip20(address token) internal pure returns (bool) {
        return bytes12(bytes20(token)) == bytes12(bytes20(MainnetEarn.OUSD));
    }
}

/// @notice Shared checks for one EarnVault on a mainnet fork: a fresh account enters and exits through the
///         vault's engine and its real venue, and the vault's accounting holds the same properties the
///         mock suites assert. Each concrete test names its vault and asserts its engine's binding.
/// @dev Nothing here broadcasts: every call runs against the fork's local state.
abstract contract EarnEngineForkTest is EarnForkTestBase {
    /// @dev Whole units of the asset each test enters with.
    uint256 internal constant UNITS = 1000;

    IEarnVault internal vault;
    address internal asset;
    address internal share;
    uint256 internal amount;

    address internal user = makeAddr("fork.user");
    address internal receiver = makeAddr("fork.receiver");

    /// @return The live EarnVault under test.
    function _vault() internal virtual returns (IEarnVault);

    function setUp() public virtual {
        forked = _selectMainnetFork();
        if (!forked) return;
        vault = _vault();
        asset = vault.asset();
        share = vault.earnShare();
        amount = UNITS * 10 ** IForkToken(asset).decimals();

        _openDeposits(vault, amount);
        _admit(share, user);
        // The receiver takes the payout, and a cancelled request's EarnShare.
        _admit(share, receiver);
        _admit(asset, receiver);
        _fund(asset, user, amount);
        vm.startPrank(user);
        IForkToken(asset).approve(address(vault), amount);
        IForkToken(share).approve(address(vault), type(uint256).max);
        vm.stopPrank();

        // Checkpoint what accrued before the test, so the test's own entries and exits are all a later
        // checkpoint can see.
        vault.accrueFees();
        _labelStack();
    }

    /// @notice An entry mints EarnShare worth no more than the deposit, and an immediate exit of all of it
    ///         pays at least its preview and no more than the deposit, without diluting other holders or
    ///         charging a fee.
    function test_fork_depositThenRedeemReturnsNoMoreThanDeposited() public onlyFork {
        uint256 supplyBefore = vault.totalEarnShares();
        uint256 othersBefore = vault.previewRedeem(supplyBefore);
        FeeState memory feesBefore = _feeState();
        uint256 heldBefore = IForkToken(share).balanceOf(user);

        uint256 earnShares = _deposit();
        assertEq(IForkToken(share).balanceOf(user) - heldBefore, earnShares, "minted to the depositor");
        assertEq(vault.totalEarnShares(), supplyBefore + earnShares, "only the deposit minted");
        uint256 preview = vault.previewRedeem(earnShares);
        assertLe(preview, amount, "entry minted more value than deposited");
        assertGe(preview, _entryFloor(), "entry lost more than the conversion bound");
        assertTrue(vault.isAccountingAligned(), "aligned after the deposit");

        uint256 before = IForkToken(asset).balanceOf(receiver);
        vm.prank(user);
        uint256 assets = vault.redeem(earnShares, receiver, preview);

        assertEq(IForkToken(asset).balanceOf(receiver) - before, assets, "measured payout");
        assertGe(assets, preview, "paid below its preview");
        assertLe(assets, amount + _roundingCredit(), "withdrew more than deposited");
        assertEq(IForkToken(share).balanceOf(user), heldBefore, "all EarnShare burned");
        assertEq(vault.totalEarnShares(), supplyBefore, "supply restored");
        assertTrue(vault.isAccountingAligned(), "aligned after the redemption");
        // Value the other holders' whole supply: one share's preview floors away losses below a base unit.
        assertGe(vault.previewRedeem(supplyBefore), othersBefore, "round trip diluted other holders");
        // The redemption checkpoints before it burns and exits, so checkpoint again to charge anything the
        // exit itself left behind as a gain.
        vault.accrueFees();
        _assertNoFeeCharged(feesBefore);
        assertTrue(vault.isAccountingAligned(), "aligned after the fee checkpoint");
    }

    /// @notice An exact withdrawal pays exactly the requested assets, burns what it previewed, and rounds
    ///         against the caller: what it paid and what the rest still redeems for stay within the deposit.
    function test_fork_withdrawExactPaysExactlyAndRoundsAgainstTheCaller() public onlyFork {
        uint256 supplyBefore = vault.totalEarnShares();
        uint256 othersBefore = vault.previewRedeem(supplyBefore);
        FeeState memory feesBefore = _feeState();
        uint256 heldBefore = IForkToken(share).balanceOf(user);
        uint256 earnShares = _deposit();
        uint256 requested = amount / 2;
        uint256 quoted = vault.previewWithdraw(requested);

        uint256 before = IForkToken(asset).balanceOf(receiver);
        vm.prank(user);
        uint256 burned = vault.withdrawExact(requested, receiver, quoted);

        assertEq(IForkToken(asset).balanceOf(receiver) - before, requested, "paid exactly the request");
        assertLe(burned, quoted, "burned more than previewed");
        uint256 rest = earnShares - burned;
        assertEq(IForkToken(share).balanceOf(user) - heldBefore, rest, "burned only what it reports");
        assertLe(requested + vault.previewRedeem(rest), amount, "withdrawal rounded in the caller's favour");
        assertTrue(vault.isAccountingAligned(), "aligned after the withdrawal");

        before = IForkToken(asset).balanceOf(receiver);
        vm.prank(user);
        uint256 assets = vault.redeem(rest, receiver, 1);
        assertEq(IForkToken(asset).balanceOf(receiver) - before, assets, "measured final payout");
        assertLe(requested + assets, amount + _roundingCredit(), "exits paid more than deposited");
        assertTrue(vault.isAccountingAligned(), "aligned after the exits");
        assertGe(vault.previewRedeem(supplyBefore), othersBefore, "exits diluted other holders");
        vault.accrueFees();
        _assertNoFeeCharged(feesBefore);
        assertTrue(vault.isAccountingAligned(), "aligned after the fee checkpoint");
    }

    function _deposit() internal returns (uint256 earnShares) {
        vm.prank(user);
        earnShares = vault.deposit(amount, user, 1);
    }

    /// @dev Units an exit may pay above the deposit from rounding remainders the venue banked on earlier
    ///      trades, which no preview includes. None unless the venue keeps such a credit.
    function _roundingCredit() internal view virtual returns (uint256) {
        return 0;
    }

    function _entryFloor() internal view returns (uint256) {
        // One basis point covers the EarnVault's conversion bound, and one unit the venue's rounding.
        uint256 loss = amount / 10_000 + 1;
        return amount > loss ? amount - loss : 0;
    }

    /// @dev What a fee charge changes: the claimable EarnShare, and the fractional remainders a charge too
    ///      small to mint a whole fee unit still books against the active configuration.
    struct FeeState {
        uint256 claimable;
        uint256[5] remainders;
    }

    function _feeState() internal view returns (FeeState memory state) {
        IEarnFees fees = IEarnFees(vault.earnFees());
        uint64 configId = fees.currentFeeConfigId();
        state.claimable = fees.totalClaimableEarnShares();
        for (uint8 slot; slot < 5; ++slot) {
            state.remainders[slot] = fees.feeRemainder(configId, slot);
        }
    }

    function _assertNoFeeCharged(FeeState memory before) internal view {
        FeeState memory current = _feeState();
        assertEq(current.claimable, before.claimable, "an entry or exit was charged as yield");
        for (uint256 slot; slot < 5; ++slot) {
            assertEq(current.remainders[slot], before.remainders[slot], "an entry or exit booked a fee remainder");
        }
    }

    function _labelStack() internal {
        vm.label(address(vault), "EarnVault");
        vm.label(vault.engine(), "Engine");
        vm.label(share, "EarnShare");
        vm.label(user, "user");
        vm.label(receiver, "receiver");
    }
}
