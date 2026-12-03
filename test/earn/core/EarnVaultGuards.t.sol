// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

// Each guard here refuses an input or an engine result with its own error, where a later check would otherwise
// refuse it with another or let it through, and each boundary admits its exact limit: initialization arguments,
// zero amounts, receivers and minimums, misreporting engines, cancellations that cannot be priced, migration floors
// on managed backing, and the distributor fee schedule.
import { Test, Vm } from "forge-std/Test.sol";
import { Clones } from "@openzeppelin/contracts/proxy/Clones.sol";
import { ERC1967Proxy } from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import { IERC165 } from "@openzeppelin/contracts/utils/introspection/IERC165.sol";
import { Simple4626Vault } from "../../../src/demo/Simple4626Vault.sol";
import { EarnFees } from "../../../src/earn/core/EarnFees.sol";
import { EarnVault } from "../../../src/earn/core/EarnVault.sol";
import { ERC4626Engine, IERC4626Vault } from "../../../src/earn/engines/erc4626/ERC4626Engine.sol";
import { FeeConfig, FixedFeeRecipient } from "../../../src/interfaces/earn/EarnFeeTypes.sol";
import { DistributorConfig, DistributorFeeUpdate } from "../../../src/interfaces/earn/EarnVaultTypes.sol";
import { IEarnVault } from "../../../src/interfaces/earn/IEarnVault.sol";
import { IEarnEngine } from "../../../src/interfaces/earn/engines/IEarnEngine.sol";
import { IEarnEngineAsyncRedeem } from "../../../src/interfaces/earn/engines/IEarnEngineAsyncRedeem.sol";
import { IEarnEngineRedeem } from "../../../src/interfaces/earn/engines/IEarnEngineRedeem.sol";
import {
    CoreMockAsyncEngine,
    CoreMockEngine,
    CoreMockToken,
    MockRateEngine,
    earnVaultTestNoFees
} from "../helpers/EarnVaultMocks.sol";
import { EarnVaultTestDeployer } from "../helpers/EarnVaultTestDeployer.sol";
import { SwallowingEngine } from "./EarnRoundingAndGuards.t.sol";
import { MockShareScaleEngine } from "./EarnVaultMigration.t.sol";

/// @dev A one-to-one engine valued by its asset balance, whose deposits, redemptions and cancellations can be told
///      to credit a set count, misreport, or move nothing.
contract GuardEngine {
    CoreMockToken public immutable assetToken;
    address public immutable earnVault;
    uint256 public creditOverride;
    bool public creditNothing;
    bool public reportOneMore;
    bool public payNothing;
    bool public cancelReturnsNothing;
    uint256 public totalSupply;
    uint96 private _nonce;
    mapping(address => uint256) public balanceOf;
    mapping(bytes32 => uint256) public queued;

    constructor(CoreMockToken asset_, address earnVault_) {
        assetToken = asset_;
        earnVault = earnVault_;
    }

    function setCreditOverride(uint256 shares) external {
        creditOverride = shares;
    }

    function setCreditNothing(bool value) external {
        creditNothing = value;
    }

    function setReportOneMore(bool value) external {
        reportOneMore = value;
    }

    function setPayNothing(bool value) external {
        payNothing = value;
    }

    function setCancelReturnsNothing(bool value) external {
        cancelReturnsNothing = value;
    }

    function asset() external view returns (address) {
        return address(assetToken);
    }

    function shareScale() external view returns (uint256) {
        return 10 ** uint256(assetToken.decimals());
    }

    function deposit(uint256 assets) external returns (uint256 shares) {
        require(assetToken.transferFrom(msg.sender, address(this), assets), "TRANSFER");
        shares = creditNothing ? 0 : creditOverride != 0 ? creditOverride : assets;
        balanceOf[msg.sender] += shares;
        totalSupply += shares;
        if (reportOneMore) return shares + 1;
    }

    function redeem(uint256 shares, address receiver, uint256) external returns (uint256 assets) {
        assets = payNothing ? 0 : valueOf(shares);
        balanceOf[msg.sender] -= shares;
        totalSupply -= shares;
        require(assetToken.transfer(receiver, assets), "TRANSFER");
    }

    function requestRedeem(uint256 shares, bytes calldata) external returns (bytes32 requestId) {
        balanceOf[msg.sender] -= shares;
        requestId = keccak256(abi.encode(address(this), _nonce++));
        queued[requestId] = shares;
    }

    function cancelRedeem(bytes32 requestId) external returns (uint256 shares) {
        shares = queued[requestId];
        delete queued[requestId];
        if (cancelReturnsNothing) {
            totalSupply -= shares;
            return 0;
        }
        balanceOf[msg.sender] += shares;
    }

    function totalShares() external view returns (uint256) {
        return balanceOf[msg.sender];
    }

    function valueOf(uint256 shares) public view returns (uint256) {
        return totalSupply == 0 ? shares : shares * assetToken.balanceOf(address(this)) / totalSupply;
    }

    function supportsInterface(bytes4 interfaceId) external pure returns (bool) {
        return interfaceId == type(IERC165).interfaceId || interfaceId == type(IEarnEngine).interfaceId
            || interfaceId == type(IEarnEngineRedeem).interfaceId
            || interfaceId == type(IEarnEngineAsyncRedeem).interfaceId;
    }
}

contract EarnVaultGuardsTest is Test {
    address internal constant OPERATOR = address(0xAD);
    address internal constant DISTRIBUTOR = address(0xD157);
    address internal constant FIXED_A = address(0xF1);
    address internal constant FIXED_B = address(0xF2);
    address internal user = makeAddr("user");
    address internal receiver = makeAddr("receiver");

    // Initialization.

    function testInitializeRejectsEachZeroAddress() public {
        (CoreMockToken share, CoreMockEngine engine, EarnVault vault, address fees) = _uninitialized();
        vm.expectRevert(EarnVault.ZeroAddress.selector);
        _initialize(vault, address(0), address(share), fees, OPERATOR, DistributorConfig(address(0), 0));
        vm.expectRevert(EarnVault.ZeroAddress.selector);
        _initialize(vault, address(engine), address(0), fees, OPERATOR, DistributorConfig(address(0), 0));
        vm.expectRevert(EarnVault.ZeroAddress.selector);
        _initialize(vault, address(engine), address(share), address(0), OPERATOR, DistributorConfig(address(0), 0));
        vm.expectRevert(EarnVault.ZeroAddress.selector);
        _initialize(vault, address(engine), address(share), fees, address(0), DistributorConfig(address(0), 0));

        _initialize(vault, address(engine), address(share), fees, OPERATOR, DistributorConfig(address(0), 0));
        assertEq(vault.operator(), OPERATOR);
    }

    function testInitializeRejectsAnEngineWithoutAnAsset() public {
        (CoreMockToken share,, EarnVault vault, address fees) = _uninitialized();
        SwallowingEngine assetless = new SwallowingEngine(CoreMockToken(address(0)));
        vm.expectRevert(EarnVault.ZeroAddress.selector);
        _initialize(vault, address(assetless), address(share), fees, OPERATOR, DistributorConfig(address(0), 0));
    }

    function testInitializeRejectsEarnFeesPairedWithAnotherVaultOrEarnShare() public {
        (CoreMockToken share, CoreMockEngine engine, EarnVault vault,) = _uninitialized();
        address otherVault = Clones.clone(address(new EarnFees()));
        EarnFees(otherVault).initialize(address(0xBEEF), address(share), earnVaultTestNoFees());
        vm.expectRevert(EarnVault.ZeroAddress.selector);
        _initialize(vault, address(engine), address(share), otherVault, OPERATOR, DistributorConfig(address(0), 0));

        CoreMockToken otherShare = new CoreMockToken("Other", "OTH", 18);
        address otherEarnShare = Clones.clone(address(new EarnFees()));
        EarnFees(otherEarnShare).initialize(address(vault), address(otherShare), earnVaultTestNoFees());
        vm.expectRevert(EarnVault.ZeroAddress.selector);
        _initialize(vault, address(engine), address(share), otherEarnShare, OPERATOR, DistributorConfig(address(0), 0));
    }

    /// @dev A distributor needs a nonzero update delay, and a deployment without one takes none.
    function testInitializeTiesTheUpdateDelayToADistributor() public {
        (CoreMockToken share, CoreMockEngine engine, EarnVault vault, address fees) = _uninitialized();
        vm.expectRevert(EarnVault.InvalidDistributorConfiguration.selector);
        _initialize(vault, address(engine), address(share), fees, OPERATOR, DistributorConfig(address(0), 1 days));
        vm.expectRevert(EarnVault.InvalidDistributorConfiguration.selector);
        _initialize(vault, address(engine), address(share), fees, OPERATOR, DistributorConfig(DISTRIBUTOR, 0));

        _initialize(vault, address(engine), address(share), fees, OPERATOR, DistributorConfig(DISTRIBUTOR, 1 days));
        assertEq(vault.distributorUpdateDelay(), 1 days);
    }

    // Role handoffs.

    function testAcceptingARoleRequiresAPendingTransfer() public {
        (, EarnVault vault) = _mockVault(18);
        vm.prank(user);
        vm.expectRevert(EarnVault.OperatorTransferNotPending.selector);
        vault.acceptOperator();
        vm.prank(user);
        vm.expectRevert(EarnVault.DistributorTransferNotPending.selector);
        vault.acceptDistributor();
    }

    // Entries.

    function testDepositRejectsZeroAssetsReceiverAndMinimum() public {
        (CoreMockEngine engine, EarnVault vault) = _mockVault(18);
        CoreMockToken asset = engine.assetToken();
        asset.mint(user, 1 ether);
        vm.startPrank(user);
        asset.approve(address(vault), type(uint256).max);
        vm.expectRevert(EarnVault.ZeroAmount.selector);
        vault.deposit(0, user, 1);
        vm.expectRevert(EarnVault.ZeroAddress.selector);
        vault.deposit(1 ether, address(0), 1);
        vm.expectRevert(EarnVault.ZeroMinimumEarnShares.selector);
        vault.deposit(1 ether, user, 0);
        vm.stopPrank();
        assertEq(asset.balanceOf(user), 1 ether);
        assertEq(vault.totalEarnShares(), 0);
    }

    function testDepositRejectsAnEngineThatMisreportsItsShares() public {
        (CoreMockToken asset, GuardEngine engine, EarnVault vault) = _guardVault();
        engine.setReportOneMore(true);
        asset.mint(user, 1 ether);
        vm.startPrank(user);
        asset.approve(address(vault), 1 ether);
        vm.expectRevert(EarnVault.InsufficientOutput.selector);
        vault.deposit(1 ether, user, 1);
        vm.stopPrank();
        assertEq(asset.balanceOf(user), 1 ether);
    }

    /// @dev Managed engine shares are stored in 128 bits, so an entry may bring exactly the largest such count.
    function testDepositAdmitsExactlyTheLargestManagedShareCount() public {
        CoreMockToken asset = new CoreMockToken("Asset", "AST", 18);
        CoreMockEngine engine = new CoreMockEngine(asset, 18);
        CoreMockToken share = new CoreMockToken("Share", "SH", 6);
        EarnVault vault = EarnVaultTestDeployer.deploy(address(engine), address(share), OPERATOR, earnVaultTestNoFees());

        uint256 assets = type(uint128).max;
        asset.mint(user, assets);
        vm.startPrank(user);
        asset.approve(address(vault), assets);
        uint256 minted = vault.deposit(assets, user, 1);
        vm.stopPrank();

        assertEq(minted, assets / 1e12);
        assertEq(vault.rawEngineShares(), assets);
        assertEq(vault.engineShares(), minted * 1e12);
        assertTrue(vault.isAccountingAligned());
    }

    /// @dev Nothing prices an entry into an empty pool while fees are off and no limit is set, so it needs no
    ///      valuation from the engine.
    function testFirstDepositNeedsNoValuationWhileFeesAreOffAndUnlimited() public {
        CoreMockToken asset = new CoreMockToken("Asset", "AST", 18);
        CoreMockAsyncEngine engine = new CoreMockAsyncEngine(asset);
        CoreMockToken share = new CoreMockToken("Share", "SH", 18);
        EarnVault vault = EarnVaultTestDeployer.deploy(address(engine), address(share), OPERATOR, earnVaultTestNoFees());
        engine.setCore(vault);
        engine.setValuationReverts(true);

        _deposit(asset, vault, 1 ether);
        assertEq(share.balanceOf(user), 1 ether);
        assertEq(vault.engineShares(), 1 ether);
    }

    function testVenueShareDepositRejectsZeroAmountsReceiverMinimumAndEmptyOutput() public {
        CoreMockToken asset = new CoreMockToken("Asset", "AST", 18);
        Simple4626Vault venue = new Simple4626Vault(address(asset), "Venue", "VEN", 18);
        ERC4626Engine engine = new ERC4626Engine(IERC4626Vault(address(venue)), address(this), "", "");
        // Six-decimal EarnShare against 18-decimal venue shares: one venue share mints less than one EarnShare unit.
        CoreMockToken share = new CoreMockToken("Share", "SH", 6);
        EarnVault vault = EarnVaultTestDeployer.deploy(address(engine), address(share), OPERATOR, earnVaultTestNoFees());
        engine.initializeEarnVault(address(vault));

        asset.mint(user, 1 ether);
        vm.startPrank(user);
        asset.approve(address(venue), 1 ether);
        venue.deposit(1 ether, user);
        venue.approve(address(engine), type(uint256).max);
        vm.expectRevert(EarnVault.ZeroAmount.selector);
        vault.depositVenueShares(0, user, 1);
        vm.expectRevert(EarnVault.ZeroAddress.selector);
        vault.depositVenueShares(1 ether, address(0), 1);
        vm.expectRevert(EarnVault.ZeroMinimumEarnShares.selector);
        vault.depositVenueShares(1 ether, user, 0);
        vm.expectRevert(EarnVault.InsufficientOutput.selector);
        vault.depositVenueShares(1, user, 1);
        vm.stopPrank();

        assertEq(venue.balanceOf(user), 1 ether);
        assertEq(vault.totalEarnShares(), 0);
    }

    // Exits.

    function testRedeemRejectsZeroEarnShareReceiverAndAnEmptyPayout() public {
        (CoreMockToken asset, GuardEngine engine, EarnVault vault) = _guardVault();
        _deposit(asset, vault, 10 ether);
        vm.startPrank(user);
        vm.expectRevert(EarnVault.ZeroAmount.selector);
        vault.redeem(0, user, 1);
        vm.expectRevert(EarnVault.ZeroAddress.selector);
        vault.redeem(1 ether, address(0), 1);
        engine.setPayNothing(true);
        vm.expectRevert(EarnVault.InsufficientOutput.selector);
        vault.redeem(1 ether, user, 1);
        vm.stopPrank();
        assertEq(vault.totalEarnShares(), 10 ether);
    }

    function testWithdrawRejectsTheZeroReceiver() public {
        (CoreMockEngine engine, EarnVault vault) = _mockVault(18);
        _deposit(engine.assetToken(), vault, 10 ether);
        vm.prank(user);
        vm.expectRevert(EarnVault.ZeroAddress.selector);
        vault.withdrawExact(1 ether, address(0), type(uint256).max);
    }

    /// @dev Surplus lets the engine burn more shares than the vault manages; the exit refuses that rather than
    ///      underflowing.
    function testWithdrawRejectsAnEngineBurningMoreThanManagedShares() public {
        (CoreMockEngine engine, EarnVault vault) = _mockVault(18);
        _deposit(engine.assetToken(), vault, 10 ether);
        _addSurplus(engine, address(vault), 5 ether);
        engine.setWithdrawBurnOverride(12 ether);
        vm.prank(user);
        vm.expectRevert(EarnVault.InsufficientOutput.selector);
        vault.withdrawExact(1 ether, user, type(uint256).max);
    }

    function testRequestRejectsZeroAmountsAndEnginesWithoutAQueue() public {
        // Six-decimal engine shares against 18-decimal EarnShare: one EarnShare unit is worth no engine share.
        CoreMockToken asset = new CoreMockToken("Asset", "AST", 6);
        CoreMockAsyncEngine engine = new CoreMockAsyncEngine(asset);
        CoreMockToken share = new CoreMockToken("Share", "SH", 18);
        EarnVault vault = EarnVaultTestDeployer.deploy(address(engine), address(share), OPERATOR, earnVaultTestNoFees());
        engine.setCore(vault);
        _deposit(asset, vault, 1e6);
        assertEq(share.balanceOf(user), 1 ether);

        vm.startPrank(user);
        share.approve(address(vault), type(uint256).max);
        vm.expectRevert(EarnVault.ZeroAmount.selector);
        vault.requestRedeem(0, "", receiver);
        vm.expectRevert(EarnVault.InsufficientOutput.selector);
        vault.requestRedeem(1, "", receiver);
        vm.stopPrank();

        engine.setAsyncSupported(false);
        vm.prank(user);
        vm.expectRevert(
            abi.encodeWithSelector(
                EarnVault.EngineCapabilityUnsupported.selector, type(IEarnEngineAsyncRedeem).interfaceId
            )
        );
        vault.requestRedeem(1 ether, "", receiver);
        assertEq(vault.openRedeemRequestCount(), 0);
        assertEq(share.balanceOf(user), 1 ether);
    }

    // Cancellations.

    function testCancelRejectsAnEngineThatReturnsNoShares() public {
        (CoreMockToken asset, GuardEngine engine, EarnVault vault) = _guardVault();
        _deposit(asset, vault, 10 ether);
        vm.startPrank(user);
        bytes32 requestId = vault.requestRedeem(10 ether, "", receiver);
        engine.setCancelReturnsNothing(true);
        vm.expectRevert(EarnVault.InsufficientOutput.selector);
        vault.cancelRedeem(requestId, 1);
        vm.stopPrank();
        assertTrue(vault.pendingRedeem(requestId).open);
    }

    /// @dev After the pool's rate doubles, a one-unit request's returned engine shares re-enter as no EarnShare.
    function testCancelRejectsAReentryOfNoEarnShare() public {
        // 18-decimal engine shares against six-decimal EarnShare: one EarnShare unit holds 1e12 engine shares.
        CoreMockToken asset = new CoreMockToken("Asset", "AST", 18);
        CoreMockAsyncEngine engine = new CoreMockAsyncEngine(asset);
        CoreMockToken share = new CoreMockToken("Share", "SH", 6);
        EarnVault vault = EarnVaultTestDeployer.deploy(address(engine), address(share), OPERATOR, earnVaultTestNoFees());
        engine.setCore(vault);
        _deposit(asset, vault, 2 ether);
        vm.startPrank(user);
        share.approve(address(vault), type(uint256).max);
        bytes32 requestId = vault.requestRedeem(1, "", receiver);
        vm.stopPrank();

        asset.mint(address(this), 2 ether);
        asset.approve(address(vault), 2 ether);
        vault.contribute(2 ether);
        assertEq(vault.convertEngineSharesToEarnShares(1e12), 0);

        vm.prank(user);
        vm.expectRevert(EarnVault.InsufficientOutput.selector);
        vault.cancelRedeem(requestId, 1);
    }

    /// @dev A charged cancellation needs a nonzero value for what returns, to split it between fees and receiver.
    function testCancelRejectsReturnedSharesValuedAtZero() public {
        (CoreMockToken asset, CoreMockAsyncEngine engine, EarnVault vault) = _asyncFeeVault();
        _deposit(asset, vault, 10 ether);
        vm.prank(user);
        bytes32 requestId = vault.requestRedeem(10 ether, "", receiver);
        engine.setRate(0);
        vm.prank(user);
        vm.expectRevert(EarnVault.InsufficientOutput.selector);
        vault.cancelRedeem(requestId, 1);
    }

    /// @dev A charged cancellation into a live pool whose backing values at zero cannot price the re-entry.
    function testCancelRejectsALivePoolValuedAtZero() public {
        (CoreMockToken asset, CoreMockAsyncEngine engine, EarnVault vault) = _asyncFeeVault();
        address holder = makeAddr("holder");
        asset.mint(holder, 1);
        vm.startPrank(holder);
        asset.approve(address(vault), 1);
        vault.deposit(1, holder, 1);
        vm.stopPrank();
        _deposit(asset, vault, 10 ether);
        vm.prank(user);
        bytes32 requestId = vault.requestRedeem(10 ether, "", receiver);

        // Halving the rate values the one remaining share at zero, while the returned shares keep value.
        engine.setRate(0.5 ether);
        vm.prank(user);
        vm.expectRevert(EarnVault.InsufficientOutput.selector);
        vault.cancelRedeem(requestId, 1);
    }

    // Surplus and accounting views.

    function testAbsorbRejectsAnEmptyPool() public {
        (CoreMockEngine engine, EarnVault vault) = _mockVault(18);
        engine.mintShares(address(vault), 5 ether);
        vm.expectRevert(EarnVault.NoEarnShares.selector);
        vault.absorbEngineShareSurplus(5 ether);
    }

    /// @dev A one-unit supply whose backing is lost converts to zero engine shares at the reset anchor, yet holds no
    ///      backing, so it is not aligned.
    function testSupplyWithoutBackingIsNotAligned() public {
        CoreMockToken asset = new CoreMockToken("Asset", "AST", 6);
        CoreMockEngine engine = new CoreMockEngine(asset, 6);
        CoreMockToken share = new CoreMockToken("Share", "SH", 18);
        EarnVault vault = EarnVaultTestDeployer.deploy(address(engine), address(share), OPERATOR, earnVaultTestNoFees());
        _deposit(asset, vault, 1e6);
        vm.startPrank(user);
        share.approve(address(vault), type(uint256).max);
        vault.redeem(1 ether - 1, user, 1);
        vm.stopPrank();
        assertEq(vault.totalEarnShares(), 1);
        assertEq(vault.engineShares(), 1);

        engine.burnShares(address(vault), 1);
        vault.accrueFees();
        assertEq(vault.engineShares(), 0);
        assertEq(vault.convertToEngineShares(1), 0);
        assertFalse(vault.isAccountingAligned());
    }

    function testCheckpointWithExactBackingReconcilesNoShortfall() public {
        (CoreMockEngine engine, EarnVault vault) = _mockVault(18);
        _deposit(engine.assetToken(), vault, 10 ether);
        assertEq(vault.rawEngineShares(), vault.engineShares());
        vm.recordLogs();
        vault.accrueFees();
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i = 0; i < logs.length; i++) {
            assertNotEq(logs[i].topics[0], IEarnVault.EngineShareShortfallReconciled.selector);
        }
    }

    // Migration.

    function testMigrateRejectsTheZeroAndCurrentEngineAndAZeroShareScale() public {
        (CoreMockEngine engine, EarnVault vault) = _mockVault(18);
        _deposit(engine.assetToken(), vault, 10 ether);
        vm.startPrank(OPERATOR);
        vm.expectRevert(EarnVault.ZeroAddress.selector);
        vault.migrateEngine(address(0), 1, 1);
        vm.expectRevert(EarnVault.SameEngine.selector);
        vault.migrateEngine(address(engine), 1, 1);

        MockShareScaleEngine unscaled = new MockShareScaleEngine(engine.assetToken(), 0);
        unscaled.initializeEarnVault(address(vault));
        vm.expectRevert(EarnVault.InvalidEngineShareScale.selector);
        vault.migrateEngine(address(unscaled), 1, 1);
        vm.stopPrank();
        assertEq(vault.engine(), address(engine));
    }

    function testMigrateRejectsAnOldEngineThatPaysNothing() public {
        (CoreMockToken asset, GuardEngine engine, EarnVault vault) = _guardVault();
        _deposit(asset, vault, 10 ether);
        engine.setPayNothing(true);
        MockRateEngine next = new MockRateEngine(asset, 1 ether);
        next.initializeEarnVault(address(vault));
        vm.prank(OPERATOR);
        vm.expectRevert(EarnVault.InsufficientOutput.selector);
        vault.migrateEngine(address(next), 1, 1);
    }

    function testMigrateRejectsANewEngineThatCreditsNothingOrMisreports() public {
        (CoreMockEngine engine, EarnVault vault) = _mockVault(18);
        CoreMockToken asset = engine.assetToken();
        _deposit(asset, vault, 10 ether);

        GuardEngine next = new GuardEngine(asset, address(vault));
        next.setCreditNothing(true);
        vm.prank(OPERATOR);
        vm.expectRevert(EarnVault.InsufficientOutput.selector);
        vault.migrateEngine(address(next), 1, 1);

        next.setCreditNothing(false);
        next.setReportOneMore(true);
        vm.prank(OPERATOR);
        vm.expectRevert(EarnVault.InsufficientOutput.selector);
        vault.migrateEngine(address(next), 1, 1);
        assertEq(vault.engine(), address(engine));
    }

    /// @dev The anchor stores engine shares in 128 bits, so a replacement may credit exactly the largest such count.
    function testMigrateAnchorsExactlyTheLargestEngineShareCount() public {
        (CoreMockEngine engine, EarnVault vault) = _mockVault(18);
        CoreMockToken asset = engine.assetToken();
        _deposit(asset, vault, 1 ether);
        GuardEngine next = new GuardEngine(asset, address(vault));
        next.setCreditOverride(type(uint128).max);

        vm.prank(OPERATOR);
        assertEq(vault.migrateEngine(address(next), 1, 1 ether), type(uint128).max);
        assertEq(vault.anchorEngineShares(), type(uint128).max);
        assertEq(vault.anchorEarnShares(), 1 ether);
        assertEq(vault.totalAssets(), 1 ether);
        assertTrue(vault.isAccountingAligned());
    }

    /// @dev With surplus beside the managed backing, both floors apply to the managed part alone.
    function testMigrateFloorsApplyToManagedBackingBesideSurplus() public {
        (CoreMockEngine engine, EarnVault vault) = _mockVault(18);
        CoreMockToken asset = engine.assetToken();
        _deposit(asset, vault, 100 ether);
        _addSurplus(engine, address(vault), 100 ether);
        MockRateEngine next = new MockRateEngine(asset, 1 ether);
        next.initializeEarnVault(address(vault));

        vm.startPrank(OPERATOR);
        vm.expectRevert(abi.encodeWithSelector(EarnVault.MinimumAssetsNotMet.selector, 150 ether, 100 ether));
        vault.migrateEngine(address(next), 1, 150 ether);
        vm.expectRevert(abi.encodeWithSelector(EarnVault.MinimumEngineSharesNotMet.selector, 150 ether, 100 ether));
        vault.migrateEngine(address(next), 150 ether, 1);
        assertEq(vault.migrateEngine(address(next), 100 ether, 100 ether), 100 ether);
        vm.stopPrank();
        assertEq(vault.engineShares(), 100 ether);
        assertEq(vault.surplusEngineShares(), 100 ether);
    }

    function testMigrateHoldsSurplusOnlyCustodyToTheShareFloor() public {
        (CoreMockEngine engine, EarnVault vault) = _mockVault(18);
        CoreMockToken asset = engine.assetToken();
        _addSurplus(engine, address(vault), 50 ether);
        MockRateEngine next = new MockRateEngine(asset, 1 ether);
        next.initializeEarnVault(address(vault));

        vm.prank(OPERATOR);
        vm.expectRevert(abi.encodeWithSelector(EarnVault.MinimumEngineSharesNotMet.selector, 51 ether, 50 ether));
        vault.migrateEngine(address(next), 51 ether, 1);
        assertEq(vault.engine(), address(engine));
    }

    /// @dev Managed backing of exactly one basis point of custody is dust: the floors cover the whole move instead.
    function testMigrateTreatsOneBasisPointOfManagedBackingAsDust() public {
        (CoreMockEngine engine, EarnVault vault) = _mockVault(18);
        CoreMockToken asset = engine.assetToken();
        _deposit(asset, vault, 1 ether);
        _addSurplus(engine, address(vault), 9_999 ether);
        MockRateEngine next = new MockRateEngine(asset, 1 ether);
        next.initializeEarnVault(address(vault));

        vm.prank(OPERATOR);
        assertEq(vault.migrateEngine(address(next), 10_000 ether, 10_000 ether), 1 ether);
        assertEq(vault.engineShares(), 1 ether);
        assertEq(vault.surplusEngineShares(), 9_999 ether);
    }

    /// @dev A live supply whose backing is gone migrates into an empty anchor at the new engine's scale.
    function testMigrateResetsTheAnchorForALiveSupplyWithoutBacking() public {
        (CoreMockEngine engine, EarnVault vault) = _mockVault(18);
        CoreMockToken asset = engine.assetToken();
        _deposit(asset, vault, 10 ether);
        engine.burnShares(address(vault), 10 ether);
        MockShareScaleEngine next = new MockShareScaleEngine(asset, 1e6);
        next.initializeEarnVault(address(vault));

        vm.prank(OPERATOR);
        assertEq(vault.migrateEngine(address(next), 1, 1), 0);
        assertEq(vault.rewardRateBaseline(), 1e6);
        assertEq(vault.anchorEngineShares(), 1e6);
        assertEq(vault.anchorEarnShares(), 1 ether);
        assertEq(vault.totalEarnShares(), 10 ether);
    }

    // Distributor fee schedule.

    function testDistributorFeeScheduleRejectsAZeroRateWithARecipient() public {
        EarnVault vault = _distributorVault(7 days);
        vm.prank(DISTRIBUTOR);
        vm.expectRevert(EarnVault.InvalidDistributorFeeConfiguration.selector);
        vault.scheduleDistributorFeeUpdate(FIXED_A, 0);
    }

    /// @dev The executable time is stored in 40 bits: a delay landing exactly on the limit schedules, and one
    ///      second later refuses rather than truncating.
    function testDistributorFeeScheduleAdmitsExactlyTheLargestExecutableTime() public {
        vm.warp(1_000);
        EarnVault vault = _distributorVault(type(uint40).max - 1_000);
        vm.prank(DISTRIBUTOR);
        vault.scheduleDistributorFeeUpdate(FIXED_A, 100);
        DistributorFeeUpdate memory pending = vault.pendingDistributorFeeUpdate();
        assertEq(pending.executableAt, type(uint40).max);

        vm.warp(1_001);
        vm.prank(DISTRIBUTOR);
        vm.expectRevert(EarnVault.InvalidDistributorFeeConfiguration.selector);
        vault.scheduleDistributorFeeUpdate(FIXED_B, 100);
    }

    /// @dev Without a distributor fee the operator may use three fixed fees, and the distributor's then joins them.
    function testDistributorFeeJoinsThreeOperatorFees() public {
        EarnVault vault = _distributorVault(7 days);
        FeeConfig memory config;
        config.fixedFeeCount = 3;
        config.fixedFees[0] = FixedFeeRecipient(FIXED_A, 1_000);
        config.fixedFees[1] = FixedFeeRecipient(FIXED_B, 1_000);
        config.fixedFees[2] = FixedFeeRecipient(address(0xF3), 1_000);
        vm.prank(OPERATOR);
        vault.setFeeConfig(config);

        vm.prank(DISTRIBUTOR);
        vault.scheduleDistributorFeeUpdate(address(0xFEE1), 500);
        vm.warp(block.timestamp + 7 days);
        vault.executeDistributorFeeUpdate();

        FeeConfig memory installed = EarnFees(vault.earnFees()).feeConfig(3);
        assertEq(installed.fixedFeeCount, 4);
        assertEq(installed.fixedFees[0].account, address(0xFEE1));
        assertEq(installed.fixedFees[3].account, address(0xF3));
    }

    // Helpers.

    function _uninitialized()
        internal
        returns (CoreMockToken share, CoreMockEngine engine, EarnVault vault, address fees)
    {
        share = new CoreMockToken("Share", "SH", 18);
        engine = new CoreMockEngine(new CoreMockToken("Asset", "AST", 18), 18);
        vault = EarnVault(address(new ERC1967Proxy(address(new EarnVault()), "")));
        fees = Clones.clone(address(new EarnFees()));
        EarnFees(fees).initialize(address(vault), address(share), earnVaultTestNoFees());
    }

    function _initialize(
        EarnVault vault,
        address engine,
        address share,
        address fees,
        address operator,
        DistributorConfig memory distributorConfig
    ) internal {
        vault.initialize(
            engine, share, fees, operator, EarnVaultTestDeployer.defaultControls(operator), distributorConfig
        );
    }

    function _mockVault(uint8 decimals) internal returns (CoreMockEngine engine, EarnVault vault) {
        CoreMockToken asset = new CoreMockToken("Asset", "AST", decimals);
        engine = new CoreMockEngine(asset, decimals);
        CoreMockToken share = new CoreMockToken("Share", "SH", decimals);
        vault = EarnVaultTestDeployer.deploy(address(engine), address(share), OPERATOR, earnVaultTestNoFees());
        vm.prank(user);
        share.approve(address(vault), type(uint256).max);
    }

    /// @dev An installed engine is never asked for its vault, so this one names none.
    function _guardVault() internal returns (CoreMockToken asset, GuardEngine engine, EarnVault vault) {
        asset = new CoreMockToken("Asset", "AST", 18);
        CoreMockToken share = new CoreMockToken("Share", "SH", 18);
        engine = new GuardEngine(asset, address(0));
        vault = EarnVaultTestDeployer.deploy(address(engine), address(share), OPERATOR, earnVaultTestNoFees());
        vm.prank(user);
        share.approve(address(vault), type(uint256).max);
    }

    function _asyncFeeVault() internal returns (CoreMockToken asset, CoreMockAsyncEngine engine, EarnVault vault) {
        asset = new CoreMockToken("Asset", "AST", 18);
        CoreMockToken share = new CoreMockToken("Share", "SH", 18);
        engine = new CoreMockAsyncEngine(asset);
        FeeConfig memory config;
        config.fixedFeeCount = 2;
        config.fixedFees[0] = FixedFeeRecipient(FIXED_A, 1_000);
        config.fixedFees[1] = FixedFeeRecipient(FIXED_B, 500);
        vault = EarnVaultTestDeployer.deploy(address(engine), address(share), OPERATOR, config);
        engine.setCore(vault);
        vm.prank(user);
        share.approve(address(vault), type(uint256).max);
    }

    function _distributorVault(uint40 delay) internal returns (EarnVault vault) {
        CoreMockToken asset = new CoreMockToken("Asset", "AST", 18);
        CoreMockEngine engine = new CoreMockEngine(asset, 18);
        CoreMockToken share = new CoreMockToken("Share", "SH", 18);
        vault = EarnVaultTestDeployer.deploy(
            address(engine),
            address(share),
            OPERATOR,
            EarnVaultTestDeployer.defaultControls(OPERATOR),
            DistributorConfig(DISTRIBUTOR, delay),
            earnVaultTestNoFees()
        );
    }

    /// @dev Engine shares the vault holds without managing them, backed by assets the engine holds.
    function _addSurplus(CoreMockEngine engine, address vault, uint256 shares) internal {
        engine.mintShares(vault, shares);
        engine.assetToken().mint(address(engine), shares);
    }

    function _deposit(CoreMockToken asset, EarnVault vault, uint256 assets) internal {
        asset.mint(user, assets);
        vm.startPrank(user);
        asset.approve(address(vault), assets);
        vault.deposit(assets, user, 1);
        vm.stopPrank();
    }
}
