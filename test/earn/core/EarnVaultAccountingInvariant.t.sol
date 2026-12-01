// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

// Accounting invariants with several depositors over real EarnVault and EarnFees, on the proportional test engine,
// the HoldEngine, the PropAMMEngine against its test venue and the UpshiftEngine against its test vault.
import { Test } from "forge-std/Test.sol";
import { StdInvariant } from "forge-std/StdInvariant.sol";
import { EarnFees } from "../../../src/earn/core/EarnFees.sol";
import { EarnVault } from "../../../src/earn/core/EarnVault.sol";
import { HoldEngine } from "../../../src/earn/engines/hold/HoldEngine.sol";
import { PropAMMEngine } from "../../../src/earn/engines/propamm/PropAMMEngine.sol";
import { UpshiftEngine } from "../../../src/earn/engines/upshift/UpshiftEngine.sol";
import { CoreMockToken } from "../helpers/EarnVaultMocks.sol";
import { EarnVaultTestDeployer } from "../helpers/EarnVaultTestDeployer.sol";
import { EarnAccountingHandler, IAccountingToken, accountingFeeConfig } from "../helpers/EarnAccountingHandler.sol";
import { PropAMMTestOracle, PropAMMTestToken, PropAMMTestVenue } from "../helpers/PropAMMEngineMocks.sol";
import { MockUpshiftShareToken, MockUpshiftVault } from "../helpers/UpshiftEngineMocks.sol";
import { ProportionalMockEngine } from "./EarnVaultInvariant.t.sol";

address constant ACCOUNTING_OPERATOR = address(0xAD);
address constant ACCOUNTING_FIXED_A = address(0xF1);
address constant ACCOUNTING_FIXED_B = address(0xF2);
address constant ACCOUNTING_EXCESS = address(0xE1);

contract ProportionalAccountingHandler is EarnAccountingHandler {
    CoreMockToken internal immutable token;

    constructor(EarnVault core_, CoreMockToken asset_)
        EarnAccountingHandler(
            core_, IAccountingToken(address(asset_)), ACCOUNTING_FIXED_A, ACCOUNTING_FIXED_B, ACCOUNTING_EXCESS
        )
    {
        token = asset_;
    }

    function _maxDeposit() internal pure override returns (uint256) {
        return 1e27;
    }

    /// @dev Yield accrues only to engine shares someone holds; the test engine hands assets it holds for no one to
    ///      its next depositor.
    function _gain(uint256 seed) internal override returns (bool) {
        if (ProportionalMockEngine(engine).totalSupply() == 0) return false;
        token.mint(engine, bound(seed, 1, 1e24));
        return true;
    }

    /// @dev Exits that empty the test engine can leave assets in it that no share claims, which its next depositor
    ///      receives.
    function _roundTripSlack() internal view override returns (uint256) {
        return ProportionalMockEngine(engine).totalSupply() == 0 ? token.balanceOf(engine) : 0;
    }

    function _lose(uint256 seed) internal override returns (bool) {
        uint256 held = token.balanceOf(engine);
        if (held <= 1) return false;
        vm.prank(engine);
        token.burn(bound(seed, 1, held - 1));
        return true;
    }

    function _engineAllows(bytes memory reason) internal pure override returns (bool) {
        return bytes4(reason) == ProportionalMockEngine.MinimumAssetsNotMet.selector;
    }
}

contract HoldAccountingHandler is EarnAccountingHandler {
    CoreMockToken internal immutable token;

    constructor(EarnVault core_, CoreMockToken asset_)
        EarnAccountingHandler(
            core_, IAccountingToken(address(asset_)), ACCOUNTING_FIXED_A, ACCOUNTING_FIXED_B, ACCOUNTING_EXCESS
        )
    {
        token = asset_;
    }

    function _maxDeposit() internal pure override returns (uint256) {
        return 1e18;
    }

    /// @dev Held assets are engine shares, so yield is a transfer to the engine that the vault then absorbs.
    function _gain(uint256 seed) internal override returns (bool) {
        uint256 amount = bound(seed, 1, 1e15);
        token.mint(engine, amount);
        _absorb(amount);
        return true;
    }

    function _lose(uint256 seed) internal override returns (bool) {
        uint256 held = token.balanceOf(engine);
        if (held <= 1) return false;
        vm.prank(engine);
        token.burn(bound(seed, 1, held - 1));
        return true;
    }

    /// @dev The vault never asks the engine for zero or for more than it holds, so no engine error is expected.
    function _engineAllows(bytes memory) internal pure override returns (bool) {
        return false;
    }
}

contract PropAMMAccountingHandler is EarnAccountingHandler {
    PropAMMTestOracle internal immutable oracle;

    constructor(EarnVault core_, PropAMMTestToken asset_, PropAMMTestOracle oracle_)
        EarnAccountingHandler(
            core_, IAccountingToken(address(asset_)), ACCOUNTING_FIXED_A, ACCOUNTING_FIXED_B, ACCOUNTING_EXCESS
        )
    {
        oracle = oracle_;
    }

    function _maxDeposit() internal pure override returns (uint256) {
        return 1e15;
    }

    /// @dev Yield and loss move the oracle price the engine values its base holding at, within 0.5 to 3.
    function _gain(uint256 seed) internal override returns (bool) {
        uint256 price = oracle.price();
        if (price >= 3e8) return false;
        oracle.set(bound(seed, price + 1, 3e8), block.timestamp);
        return true;
    }

    function _lose(uint256 seed) internal override returns (bool) {
        uint256 price = oracle.price();
        if (price <= 5e7) return false;
        oracle.set(bound(seed, 5e7, price - 1), block.timestamp);
        return true;
    }

    /// @dev The venue carries the engine's rounding credit, in quote units times the oracle's 1e8, into its next
    ///      trade. The credit stays below the price, at most 3e8 here, so a trip can return at most two whole quote
    ///      units above its deposit.
    function _roundTripSlack() internal pure override returns (uint256) {
        return 2;
    }

    function _afterWarp() internal override {
        oracle.set(oracle.price(), block.timestamp);
    }

    /// @dev An exact withdrawal the venue's carried credit already covers needs no base, which the engine refuses
    ///      to quote.
    function _engineRefusesQuote(bytes memory reason) internal pure override returns (bool) {
        return bytes4(reason) == PropAMMEngine.InvalidAmount.selector;
    }

    /// @dev An amount too small to buy one base unit is refused by the engine's quote check, and a sale paying
    ///      nothing by the venue.
    function _engineAllows(bytes memory reason) internal pure override returns (bool) {
        return bytes4(reason) == PropAMMEngine.QuoteMismatch.selector
            || keccak256(reason) == keccak256(abi.encodeWithSignature("Error(string)", "limit"));
    }
}

contract UpshiftAccountingHandler is EarnAccountingHandler {
    CoreMockToken internal immutable token;
    MockUpshiftVault internal immutable upshift;

    constructor(EarnVault core_, CoreMockToken asset_, MockUpshiftVault upshift_)
        EarnAccountingHandler(
            core_, IAccountingToken(address(asset_)), ACCOUNTING_FIXED_A, ACCOUNTING_FIXED_B, ACCOUNTING_EXCESS
        )
    {
        token = asset_;
        upshift = upshift_;
    }

    function _maxDeposit() internal pure override returns (uint256) {
        return 1e15;
    }

    /// @dev Yield and loss move the vault's NAV, which prices every receipt token the engine holds. Yield accrues
    ///      only to receipt tokens someone holds.
    function _gain(uint256 seed) internal override returns (bool) {
        if (CoreMockToken(upshift.lpTokenAddress()).totalSupply() == 0) return false;
        token.mint(address(upshift), bound(seed, 1, 1e15));
        return true;
    }

    /// @dev A vault with no receipt tokens outstanding mints its next deposit one to one, so that depositor also
    ///      receives what rounding left in it.
    function _roundTripSlack() internal view override returns (uint256) {
        return CoreMockToken(upshift.lpTokenAddress()).totalSupply() == 0 ? token.balanceOf(address(upshift)) : 0;
    }

    /// @dev Loses up to a tenth of the vault's NAV, so it never reaches zero with receipt tokens outstanding.
    function _lose(uint256 seed) internal override returns (bool) {
        uint256 nav = upshift.getTotalAssets();
        if (nav < 10) return false;
        vm.prank(address(upshift));
        token.burn(bound(seed, 1, nav / 10));
        return true;
    }

    /// @dev The operator reports NAV again, as it does on schedule, so deposits and fee valuation stay fresh.
    function _afterWarp() internal override {
        upshift.updateTotalAssets(upshift.externalAssets());
    }

    /// @dev An amount too small to mint a receipt token, or a redemption worth nothing, is refused.
    function _engineAllows(bytes memory reason) internal pure override returns (bool) {
        return bytes4(reason) == UpshiftEngine.NoVenueSharesReceived.selector
            || bytes4(reason) == MockUpshiftVault.AmountTooLow.selector;
    }
}

abstract contract EarnAccountingInvariantBase is StdInvariant, Test {
    EarnVault internal core;
    EarnFees internal fees;
    IAccountingToken internal earnShare;
    EarnAccountingHandler internal handler;

    function _target(EarnAccountingHandler handler_) internal {
        _target(handler_, true);
    }

    /// @param exactWithdraw Whether the engine supports exact withdrawal; without it its actions are left out.
    function _target(EarnAccountingHandler handler_, bool exactWithdraw) internal {
        handler = handler_;
        core = handler_.core();
        fees = handler_.fees();
        earnShare = handler_.earnShare();
        bytes4[] memory all = new bytes4[](11);
        all[0] = EarnAccountingHandler.deposit.selector;
        all[1] = EarnAccountingHandler.redeem.selector;
        all[2] = EarnAccountingHandler.roundTripRedeem.selector;
        all[3] = EarnAccountingHandler.contribute.selector;
        all[4] = EarnAccountingHandler.gain.selector;
        all[5] = EarnAccountingHandler.lose.selector;
        all[6] = EarnAccountingHandler.warp.selector;
        all[7] = EarnAccountingHandler.checkpoint.selector;
        all[8] = EarnAccountingHandler.claim.selector;
        all[9] = EarnAccountingHandler.withdrawExact.selector;
        all[10] = EarnAccountingHandler.roundTripWithdraw.selector;
        uint256 count = exactWithdraw ? 11 : 9;
        bytes4[] memory selectors = new bytes4[](count);
        for (uint256 i = 0; i < count; i++) {
            selectors[i] = all[i];
        }
        targetContract(address(handler_));
        targetSelector(FuzzSelector({ addr: address(handler_), selectors: selectors }));
    }

    /// @dev Covers the round trips, the value per EarnShare, the fee model and the high-water rule, which the
    ///      handler checks on every action.
    function invariant_actionsMatchTheAccountingModel() public view {
        assertEq(handler.violation(), "");
    }

    function invariant_recipientClaimsSumToTotal() public view {
        uint256 sum;
        for (uint256 i = 0; i < 3; i++) {
            sum += fees.claimableEarnShares(handler.recipients(i));
        }
        assertEq(sum, fees.totalClaimableEarnShares());
        assertEq(earnShare.balanceOf(address(fees)), fees.totalClaimableEarnShares() + 1);
    }

    function invariant_feesNeverChargeAheadOfTheExactFee() public view {
        uint8[3] memory slots = [0, 1, 4];
        for (uint256 i = 0; i < 3; i++) {
            assertLe(handler.chargedAssets(slots[i]) * 10_000, handler.owedBps(slots[i]));
        }
    }

    function invariant_backingStaysAligned() public view {
        assertTrue(core.isAccountingAligned());
    }
}

contract ProportionalEngineAccountingInvariantTest is EarnAccountingInvariantBase {
    function setUp() public {
        CoreMockToken asset = new CoreMockToken("Asset", "AST", 18);
        CoreMockToken share = new CoreMockToken("Share", "SH", 18);
        ProportionalMockEngine engine = new ProportionalMockEngine(asset, 18);
        EarnVault vault = EarnVaultTestDeployer.deploy(
            address(engine),
            address(share),
            ACCOUNTING_OPERATOR,
            accountingFeeConfig(ACCOUNTING_FIXED_A, ACCOUNTING_FIXED_B, ACCOUNTING_EXCESS)
        );
        _target(new ProportionalAccountingHandler(vault, asset));
    }
}

contract HoldEngineAccountingInvariantTest is EarnAccountingInvariantBase {
    function setUp() public {
        CoreMockToken asset = new CoreMockToken("USD", "USD", 6);
        CoreMockToken share = new CoreMockToken("Earn USD", "eUSD", 6);
        HoldEngine engine = new HoldEngine(address(asset), address(this), "Hold USD", "hUSD");
        EarnVault vault = EarnVaultTestDeployer.deploy(
            address(engine),
            address(share),
            ACCOUNTING_OPERATOR,
            accountingFeeConfig(ACCOUNTING_FIXED_A, ACCOUNTING_FIXED_B, ACCOUNTING_EXCESS)
        );
        engine.initializeEarnVault(address(vault));
        _target(new HoldAccountingHandler(vault, asset));
    }
}

contract PropAMMEngineAccountingInvariantTest is EarnAccountingInvariantBase {
    function setUp() public {
        vm.warp(1_800_000_000);
        PropAMMTestToken quote = new PropAMMTestToken("USDC.e");
        PropAMMTestToken base = new PropAMMTestToken("BASE");
        PropAMMTestOracle oracle = new PropAMMTestOracle();
        PropAMMTestVenue pool = new PropAMMTestVenue(base, quote, oracle);
        PropAMMEngine engine = new PropAMMEngine(address(pool), address(this), 1 days, bytes32(uint256(1)));
        CoreMockToken share = new CoreMockToken("Earn Base", "eBASE", 6);
        EarnVault vault = EarnVaultTestDeployer.deploy(
            address(engine),
            address(share),
            ACCOUNTING_OPERATOR,
            accountingFeeConfig(ACCOUNTING_FIXED_A, ACCOUNTING_FIXED_B, ACCOUNTING_EXCESS)
        );
        engine.initializeEarnVault(address(vault));
        base.mint(address(pool), 1e30);
        quote.mint(address(pool), 1e30);
        _target(new PropAMMAccountingHandler(vault, quote, oracle));
    }
}

contract UpshiftEngineAccountingInvariantTest is EarnAccountingInvariantBase {
    function setUp() public {
        vm.warp(1_800_000_000);
        CoreMockToken asset = new CoreMockToken("USD", "USD", 6);
        CoreMockToken share = new CoreMockToken("Earn USD", "eUSD", 6);
        MockUpshiftShareToken receipt = new MockUpshiftShareToken("Upshift USD", "upUSD", 6);
        MockUpshiftVault upshift = new MockUpshiftVault(address(asset), address(receipt));
        receipt.setVault(address(upshift));
        UpshiftEngine engine = new UpshiftEngine(upshift, address(this), 2 days, "Upshift USD", "upUSD");
        EarnVault vault = EarnVaultTestDeployer.deploy(
            address(engine),
            address(share),
            ACCOUNTING_OPERATOR,
            accountingFeeConfig(ACCOUNTING_FIXED_A, ACCOUNTING_FIXED_B, ACCOUNTING_EXCESS)
        );
        engine.initializeEarnVault(address(vault));
        // The handler reports NAV after each warp as the vault's operator.
        UpshiftAccountingHandler handler_ = new UpshiftAccountingHandler(vault, asset, upshift);
        _target(handler_, false);
    }
}
