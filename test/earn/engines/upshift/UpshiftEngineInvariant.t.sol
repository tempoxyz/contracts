// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

// Stateful Upshift custody and claim-ledger invariants.
// The handler intentionally co-locates contracts, calls tracked ledgers in loops, and uses bounded test fixtures.
// forge-lint: disable-start(calls-loop,multi-contract-file,unsafe-typecast,unused-return)
import { Test } from "forge-std/Test.sol";

import { EarnVault } from "../../../../src/earn/core/EarnVault.sol";
import { UpshiftEngine } from "../../../../src/earn/engines/upshift/UpshiftEngine.sol";
import { FeeConfig } from "../../../../src/interfaces/earn/EarnFeeTypes.sol";
import { EarnVaultTestDeployer } from "../../helpers/EarnVaultTestDeployer.sol";
import { CoreMockToken, FaultyMockToken } from "../../helpers/EarnVaultMocks.sol";
import { RevertRecordingHandler } from "../../helpers/RevertRecordingHandler.sol";
import { MockUpshiftShareToken, MockUpshiftVault } from "../../helpers/UpshiftEngineMocks.sol";

contract UpshiftEngineHandler is RevertRecordingHandler {
    uint256 private constant MAX_REQUESTS = 32;
    /// @dev Error(string), which the mock vault and token use for idle-cash shortfalls and blocked receivers.
    bytes4 private constant ERROR_STRING = 0x08c379a0;
    /// @dev The EarnVault's failed token call, when it cannot pay a blocked receiver.
    bytes4 private constant TOKEN_CALL_FAILED = bytes4(keccak256("TokenCallFailed()"));

    FaultyMockToken public immutable asset;
    CoreMockToken public immutable share;
    MockUpshiftShareToken public immutable receipt;
    MockUpshiftVault public immutable upshift;
    UpshiftEngine public immutable engine;
    EarnVault public immutable vault;
    address public immutable operator;

    address[] private actors;
    bytes32[] private requestIds;
    mapping(bytes32 requestId => address requester) public requesterOf;

    /// @dev Set when a settlement paid its requester anything but what the vault paid its receiver.
    bool public settlementMismatch;
    uint256 public settledCount;
    /// @dev Set once a deposit restarted EarnShare supply that had no backing.
    bool public restarted;
    /// @dev Set when an action moved surplus engine shares other than as a restart and entry rounding may.
    bool public surplusMismatch;

    constructor(
        FaultyMockToken asset_,
        CoreMockToken share_,
        MockUpshiftShareToken receipt_,
        MockUpshiftVault upshift_,
        UpshiftEngine engine_,
        EarnVault vault_,
        address operator_,
        address[] memory actors_
    ) {
        asset = asset_;
        share = share_;
        receipt = receipt_;
        upshift = upshift_;
        engine = engine_;
        vault = vault_;
        operator = operator_;
        actors = actors_;
    }

    // --- holder actions ---

    function deposit(uint256 actorSeed, uint256 rawAssets) external {
        address actor = _actor(actorSeed);
        uint256 assets = bound(rawAssets, 1e3, 100_000e6);
        // A loss can leave EarnShare supply with no backing; the vault then refuses an entry too small to restart it.
        bool unbacked = vault.totalEarnShares() != 0 && vault.totalAssets() == 0;
        uint256 rawBefore = vault.rawEngineShares();
        uint256 managedBefore = vault.engineShares();
        uint256 surplusBefore = vault.surplusEngineShares();
        vm.prank(actor);
        try vault.deposit(assets, actor, 1) { }
        catch (bytes memory reason) {
            // A backed entry at an anchor off one engine share per EarnShare can lose more than a basis point to
            // rounding; a restart enters at the empty-pool anchor, which cannot.
            _expectOnly(
                reason,
                UpshiftEngine.StaleNav.selector,
                UpshiftEngine.InvalidNavTimestamp.selector,
                UpshiftEngine.NoVenueSharesReceived.selector,
                unbacked
                    ? EarnVault.ActiveSupplyWithoutBacking.selector
                    : (_anchorIsDiluted() ? EarnVault.ExcessiveConversionLoss.selector : bytes4(0))
            );
            return;
        }
        // A restart moves the worthless managed engine shares to surplus, and an entry leaves at most a basis point
        // of the engine shares it brought unrepresented there.
        if (unbacked) restarted = true;
        uint256 allowed = (unbacked ? managedBefore : 0) + (vault.rawEngineShares() - rawBefore) / 10_000;
        uint256 surplusAfter = vault.surplusEngineShares();
        if (surplusAfter < surplusBefore || surplusAfter - surplusBefore > allowed) surplusMismatch = true;
    }

    function redeem(uint256 actorSeed, uint256 rawShares) external keepsSurplus {
        address actor = _actor(actorSeed);
        uint256 balance = share.balanceOf(actor);
        if (balance == 0) return;
        uint256 earnShares = bound(rawShares, 1, balance);
        bool dust = _isDust(earnShares);
        vm.prank(actor);
        try vault.redeem(earnShares, actor, 1) { }
        catch (bytes memory reason) {
            // An amount that converts to no engine shares never reaches the engine.
            if (dust) {
                _expectOnly(reason, EarnVault.InsufficientOutput.selector);
                return;
            }
            _expectOnly(
                reason,
                MockUpshiftVault.WithdrawalsPaused.selector,
                MockUpshiftVault.AmountTooLow.selector,
                UpshiftEngine.InsufficientAssetsReceived.selector,
                ERROR_STRING
            );
        }
    }

    function request(uint256 actorSeed, uint256 rawShares) external keepsSurplus {
        if (requestIds.length >= MAX_REQUESTS) return;
        address actor = _actor(actorSeed);
        uint256 balance = share.balanceOf(actor);
        if (balance == 0) return;
        uint256 earnShares = bound(rawShares, 1, balance);
        bool dust = _isDust(earnShares);
        bool diluted = _anchorIsDiluted();
        vm.prank(actor);
        try vault.requestRedeem(earnShares, bytes("")) returns (bytes32 id) {
            requestIds.push(id);
            requesterOf[id] = actor;
        } catch (bytes memory reason) {
            // The vault checks that the asset accepts the receiver before anything else can fail.
            if (asset.blockedRecipient(actor)) return _expectOnly(reason, TOKEN_CALL_FAILED, bytes4(0), bytes4(0));
            // Off one engine share per EarnShare, an amount can convert to none or lose more than a basis point.
            _expectOnly(
                reason,
                MockUpshiftVault.WithdrawalsPaused.selector,
                MockUpshiftVault.AmountTooLow.selector,
                dust ? EarnVault.InsufficientOutput.selector : bytes4(0),
                diluted ? EarnVault.ExcessiveConversionLoss.selector : bytes4(0)
            );
        }
    }

    // --- settlement ---

    /// @dev Anyone settles; the requester must receive exactly what the vault paid the request's receiver.
    function settle(uint256 seed) external keepsSurplus {
        bytes32 id = _findOpen(seed);
        if (id == bytes32(0)) return;
        address receiver = address(uint160(uint256(id)));
        address requester = requesterOf[id];
        uint256 receiverBefore = asset.balanceOf(receiver);
        uint256 venueBefore = asset.balanceOf(address(upshift));
        uint256 requesterBefore = asset.balanceOf(requester);
        try engine.settleRedeem(id) returns (uint256 assets) {
            uint256 paidByVenue = venueBefore - asset.balanceOf(address(upshift));
            uint256 received = asset.balanceOf(requester) - requesterBefore;
            if (received != assets || assets != receiverBefore + paidByVenue || asset.balanceOf(receiver) != 0) {
                settlementMismatch = true;
            }
            settledCount++;
        } catch (bytes memory reason) {
            _expectOnly(
                reason,
                MockUpshiftVault.TooEarly.selector,
                MockUpshiftVault.WithdrawalsPaused.selector,
                ERROR_STRING,
                TOKEN_CALL_FAILED
            );
        }
    }

    /// @dev The vault's operator pays every receiver queued for an open request's date.
    function operatorPay(uint256 seed) external {
        bytes32 id = _findOpen(seed);
        if (id == bytes32(0)) return;
        (,,, uint256 year, uint256 month, uint256 day) = engine.getClaim(id);
        vm.prank(operator);
        try upshift.processAllClaimsByDate(year, month, day, MAX_REQUESTS) { }
        catch (bytes memory reason) {
            _expectOnly(
                reason,
                MockUpshiftVault.WithdrawalsPaused.selector,
                MockUpshiftVault.NothingToProcess.selector,
                ERROR_STRING
            );
        }
    }

    // --- venue and environment ---

    function gain(uint256 rawAmount) external {
        asset.mint(address(upshift), bound(rawAmount, 0, 10_000e6));
    }

    /// @dev Loses up to a tenth of the vault's NAV from its idle cash. NAV never reaches zero with receipt
    ///      tokens outstanding, a total loss the fixture cannot price.
    function loss(uint256 rawAmount) external {
        uint256 nav = upshift.getTotalAssets();
        if (nav < 10) return;
        uint256 amount = bound(rawAmount, 1, nav / 10);
        vm.prank(address(upshift));
        asset.burn(amount);
    }

    function reportNav() external {
        upshift.updateTotalAssets(upshift.externalAssets());
    }

    function setFees(uint256 rawWithdrawalFee, uint256 rawInstantFee) external {
        upshift.setFees(bound(rawWithdrawalFee, 0, 500), bound(rawInstantFee, 0, 500));
    }

    function setWithdrawalsPaused(bool paused) external {
        upshift.setPaused(false, paused);
    }

    function setBlocked(uint256 actorSeed, bool blocked) external {
        asset.setBlockedRecipient(_actor(actorSeed), blocked);
    }

    function warp(uint256 rawSeconds) external {
        vm.warp(block.timestamp + bound(rawSeconds, 0, 3 days));
    }

    // --- views ---

    function requestCount() external view returns (uint256) {
        return requestIds.length;
    }

    function requestIdAt(uint256 index) external view returns (bytes32) {
        return requestIds[index];
    }

    /// @dev Exits and settlements move managed and raw engine shares together, so they never change surplus.
    modifier keepsSurplus() {
        uint256 surplusBefore = vault.surplusEngineShares();
        _;
        if (vault.surplusEngineShares() != surplusBefore) surplusMismatch = true;
    }

    /// @dev Whether the anchor is off one engine share per EarnShare, as it can be only after a restart: every
    ///      other entry and exit in this suite converts one to one.
    function _anchorIsDiluted() private view returns (bool) {
        return vault.anchorEngineShares() != vault.anchorEarnShares();
    }

    /// @dev Whether `earnShares` converts to no engine shares at the anchor.
    function _isDust(uint256 earnShares) private view returns (bool) {
        return earnShares * vault.anchorEngineShares() < vault.anchorEarnShares();
    }

    function _actor(uint256 seed) private view returns (address) {
        return actors[seed % actors.length];
    }

    function _findOpen(uint256 seed) private view returns (bytes32 id) {
        uint256 count = requestIds.length;
        if (count == 0) return bytes32(0);
        uint256 start = seed % count;
        for (uint256 i = 0; i < count; i++) {
            id = requestIds[(start + i) % count];
            (UpshiftEngine.ClaimStatus status,,,,,) = engine.getClaim(id);
            if (status == UpshiftEngine.ClaimStatus.Open) return id;
        }
        return bytes32(0);
    }
}

contract UpshiftEngineInvariantTest is Test {
    FaultyMockToken private asset;
    CoreMockToken private share;
    MockUpshiftShareToken private receipt;
    MockUpshiftVault private upshift;
    UpshiftEngine private engine;
    EarnVault private vault;
    UpshiftEngineHandler private handler;

    function setUp() public {
        vm.warp(1_800_000_000);
        asset = new FaultyMockToken("USD", "USD", 6);
        share = new CoreMockToken("Earn USD", "eUSD", 6);
        receipt = new MockUpshiftShareToken("Upshift USD", "upUSD", 6);
        upshift = new MockUpshiftVault(address(asset), address(receipt));
        receipt.setVault(address(upshift));
        engine = new UpshiftEngine(upshift, address(this), 2 days, "Upshift USD", "upUSD");
        FeeConfig memory noFees;
        vault = EarnVaultTestDeployer.deploy(address(engine), address(share), address(this), noFees);
        engine.initializeEarnVault(address(vault));

        address[] memory actors = new address[](3);
        actors[0] = makeAddr("alice");
        actors[1] = makeAddr("bob");
        actors[2] = makeAddr("carol");
        for (uint256 i = 0; i < actors.length; i++) {
            asset.mint(actors[i], 10_000_000e6);
            vm.startPrank(actors[i]);
            asset.approve(address(vault), type(uint256).max);
            share.approve(address(vault), type(uint256).max);
            vm.stopPrank();
        }

        handler = new UpshiftEngineHandler(asset, share, receipt, upshift, engine, vault, address(this), actors);

        bytes4[] memory selectors = new bytes4[](12);
        selectors[0] = UpshiftEngineHandler.deposit.selector;
        selectors[1] = UpshiftEngineHandler.redeem.selector;
        selectors[2] = UpshiftEngineHandler.request.selector;
        selectors[3] = UpshiftEngineHandler.settle.selector;
        selectors[4] = UpshiftEngineHandler.operatorPay.selector;
        selectors[5] = UpshiftEngineHandler.gain.selector;
        selectors[6] = UpshiftEngineHandler.loss.selector;
        selectors[7] = UpshiftEngineHandler.reportNav.selector;
        selectors[8] = UpshiftEngineHandler.setFees.selector;
        selectors[9] = UpshiftEngineHandler.setWithdrawalsPaused.selector;
        selectors[10] = UpshiftEngineHandler.setBlocked.selector;
        selectors[11] = UpshiftEngineHandler.warp.selector;

        targetContract(address(handler));
        targetSelector(FuzzSelector({ addr: address(handler), selectors: selectors }));
    }

    function invariant_actionsRevertOnlyWithExpectedErrors() public view {
        assertFalse(handler.revertedUnexpectedly(), vm.toString(handler.unexpectedRevertReason()));
    }

    /// The base asset never rests on the engine, and both allowances to the vault stay at the standing unit.
    function invariant_engineHoldsNoBaseAssetAndOnlyStandingAllowances() public view {
        assertEq(asset.balanceOf(address(engine)), 0);
        assertEq(asset.allowance(address(engine), address(upshift)), 1);
        assertEq(receipt.allowance(address(engine), address(upshift)), 1);
    }

    /// The EarnVault's managed engine shares are exactly the receipt tokens the engine holds, except the surplus a
    /// restart of unbacked supply strands and later entries' rounding leaves, which the handler bounds per action.
    function invariant_earnVaultTracksEveryReceiptToken() public view {
        uint256 held = receipt.balanceOf(address(engine));
        assertEq(vault.rawEngineShares(), held);
        assertFalse(handler.surplusMismatch());
        if (handler.restarted()) return;
        assertEq(vault.engineShares(), held);
        assertEq(vault.surplusEngineShares(), 0);
    }

    /// Open claims are the EarnVault's open requests. Each is either still queued on the vault for at least
    /// its shares or already paid to its receiver; a settled claim's receiver holds nothing.
    function invariant_claimLedgerMatchesTheVaults() public view {
        uint256 open;
        uint256 count = handler.requestCount();
        for (uint256 i = 0; i < count; i++) {
            bytes32 id = handler.requestIdAt(i);
            (
                UpshiftEngine.ClaimStatus status,
                address receiver,
                uint256 engineShares,
                uint256 year,
                uint256 month,
                uint256 day
            ) = engine.getClaim(id);
            uint256 queued = upshift.getBurnableAmountByReceiver(year, month, day, receiver);
            if (status == UpshiftEngine.ClaimStatus.Open) {
                open++;
                assertTrue(queued == 0 || queued >= engineShares);
                assertTrue(vault.pendingRedeem(id).open);
                assertEq(vault.pendingRedeem(id).requester, handler.requesterOf(id));
            } else {
                assertEq(uint8(status), uint8(UpshiftEngine.ClaimStatus.Settled));
                assertEq(queued, 0);
                assertEq(asset.balanceOf(receiver), 0);
                assertFalse(vault.pendingRedeem(id).open);
            }
        }
        assertEq(vault.openRedeemRequestCount(), open);
    }

    /// Every settlement paid its requester exactly what the vault paid that request's receiver.
    function invariant_settlementPaysWhatTheVaultPaid() public view {
        assertFalse(handler.settlementMismatch());
    }

    /// After a small loss a one-share residue is worth nothing, so the next deposit restarts the pool and strands
    /// that share as surplus, and the residue's EarnShare then converts to no engine shares.
    function testRestartStrandsWorthlessResidueAsSurplus() public {
        handler.deposit(4516, 4_102_972_973);
        handler.loss(
            52_218_082_703_142_824_925_019_312_907_684_194_342_792_574_042_105_389_563_648_853_012_054_833_000_007
        );
        handler.request(
            1_459_294_165_877_830_891_116_176_828_438_649_837_693_346_711_864_304_752_010_915_734_391_767,
            type(uint256).max - 1
        );
        assertEq(vault.engineShares(), 1);
        assertEq(vault.totalAssets(), 0);

        handler.deposit(16_079, 2_233_625_728);
        assertTrue(handler.restarted());
        assertEq(vault.surplusEngineShares(), 1);

        // The handler rethrows the error it expects.
        vm.expectRevert(EarnVault.InsufficientOutput.selector);
        handler.redeem(7870, 118e18);
        invariant_actionsRevertOnlyWithExpectedErrors();
        invariant_earnVaultTracksEveryReceiptToken();
    }
}
