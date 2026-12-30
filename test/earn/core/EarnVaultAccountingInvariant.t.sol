// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

// Accounting and fair-value invariants with several depositors over real EarnVault and EarnFees, on the proportional
// test engine, the HoldEngine, the ERC4626Engine against the demo ERC-4626 vault, the PropAMMEngine against its test
// venue, the UpshiftEngine against its test vault and the VedaEngine against its test venue, whose queue adds async
// requests, settlements and cancellations.
import { Test } from "forge-std/Test.sol";
import { StdInvariant } from "forge-std/StdInvariant.sol";
import { EarnFees } from "../../../src/earn/core/EarnFees.sol";
import { EarnVault } from "../../../src/earn/core/EarnVault.sol";
import { Simple4626Vault } from "../../../src/demo/Simple4626Vault.sol";
import { ERC4626Engine, IERC4626Vault } from "../../../src/earn/engines/erc4626/ERC4626Engine.sol";
import { HoldEngine } from "../../../src/earn/engines/hold/HoldEngine.sol";
import { PropAMMEngine } from "../../../src/earn/engines/propamm/PropAMMEngine.sol";
import { UpshiftEngine } from "../../../src/earn/engines/upshift/UpshiftEngine.sol";
import { VedaEngine } from "../../../src/earn/engines/veda/VedaEngine.sol";
import { VedaPeripheryRegistry } from "../../../src/earn/engines/veda/VedaPeripheryRegistry.sol";
import { IEarnFees } from "../../../src/interfaces/earn/IEarnFees.sol";
import { IEarnEngine } from "../../../src/interfaces/earn/engines/IEarnEngine.sol";
import { IAccountant } from "../../../src/interfaces/external/veda/IAccountant.sol";
import { IBoringQueue } from "../../../src/interfaces/external/veda/IBoringQueue.sol";
import { IBoringVault } from "../../../src/interfaces/external/veda/IBoringVault.sol";
import { ITeller } from "../../../src/interfaces/external/veda/ITeller.sol";
import { IVedaPeripheryRegistry } from "../../../src/interfaces/external/veda/IVedaPeripheryRegistry.sol";
import { OnChainWithdraw, VedaRedeemRequest } from "../../../src/interfaces/external/veda/VedaTypes.sol";
import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";
import { CoreMockToken } from "../helpers/EarnVaultMocks.sol";
import { EarnVaultTestDeployer } from "../helpers/EarnVaultTestDeployer.sol";
import { EarnAccountingHandler, IAccountingToken, accountingFeeConfig } from "../helpers/EarnAccountingHandler.sol";
import { PropAMMTestOracle, PropAMMTestToken, PropAMMTestVenue } from "../helpers/PropAMMEngineMocks.sol";
import { MockUpshiftShareToken, MockUpshiftVault } from "../helpers/UpshiftEngineMocks.sol";
import { MockAccountant, MockAsset, MockBoringVault, MockQueue, MockTeller } from "../helpers/VedaEngineMocks.sol";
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

    function _engineAllows(bytes memory reason, Call) internal pure override returns (bool) {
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
    function _engineAllows(bytes memory, Call) internal pure override returns (bool) {
        return false;
    }
}

contract ERC4626AccountingHandler is EarnAccountingHandler {
    CoreMockToken internal immutable token;
    Simple4626Vault internal immutable venue;

    constructor(EarnVault core_, CoreMockToken asset_, Simple4626Vault venue_)
        EarnAccountingHandler(
            core_, IAccountingToken(address(asset_)), ACCOUNTING_FIXED_A, ACCOUNTING_FIXED_B, ACCOUNTING_EXCESS
        )
    {
        token = asset_;
        venue = venue_;
    }

    function _maxDeposit() internal pure override returns (uint256) {
        return 1e15;
    }

    /// @dev Yield and loss move the assets the venue holds, which price every venue share the engine holds. Yield
    ///      accrues only to venue shares someone holds.
    function _gain(uint256 seed) internal override returns (bool) {
        if (venue.totalSupply() == 0) return false;
        token.mint(address(venue), bound(seed, 1, 1e15));
        return true;
    }

    /// @dev Loses up to a tenth of the venue's assets, so they never reach zero with venue shares outstanding.
    function _lose(uint256 seed) internal override returns (bool) {
        uint256 held = token.balanceOf(address(venue));
        if (held < 10) return false;
        vm.prank(address(venue));
        token.burn(bound(seed, 1, held / 10));
        return true;
    }

    /// @dev A venue with no shares outstanding mints its next deposit one to one, so that depositor also receives
    ///      what rounding left in it.
    function _roundTripSlack() internal view override returns (uint256) {
        return venue.totalSupply() == 0 ? token.balanceOf(address(venue)) : 0;
    }

    /// @dev The venue refuses a deposit minting no share or a redemption paying nothing with the same error the
    ///      vault uses, so no engine error is expected.
    function _engineAllows(bytes memory, Call) internal pure override returns (bool) {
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

    /// @dev An exit sells base the engine values at the floored oracle price, and the carried credit, below three
    ///      quote units here, adds to the sale.
    function _exitSlack() internal pure override returns (uint256) {
        return 3;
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
    function _engineAllows(bytes memory reason, Call) internal pure override returns (bool) {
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
    function _engineAllows(bytes memory reason, Call) internal pure override returns (bool) {
        return bytes4(reason) == UpshiftEngine.NoVenueSharesReceived.selector
            || bytes4(reason) == MockUpshiftVault.AmountTooLow.selector;
    }
}

contract VedaAccountingHandler is EarnAccountingHandler {
    address internal constant SOLVER = address(0x5017E5);

    MockAsset internal immutable token;
    MockBoringVault internal immutable venue;
    MockAccountant internal immutable accountant;
    MockQueue internal immutable queue;
    VedaEngine internal immutable veda;
    address internal immutable engineOwner;

    bytes32[] internal requests;
    /// @dev Each open request's requester, who is also its receiver, the venue shares it queued, the payout the queue
    ///      recorded for the engine's claim, and whether it recorded a fee snapshot.
    mapping(bytes32 => address) internal requester;
    mapping(bytes32 => uint256) internal queued;
    mapping(bytes32 => uint256) internal quoted;
    mapping(bytes32 => bool) internal snapshotted;
    uint256 public openRequests;
    uint256 public queuedVenueShares;

    constructor(
        EarnVault core_,
        MockAsset asset_,
        MockBoringVault venue_,
        MockAccountant accountant_,
        MockQueue queue_,
        address engineOwner_
    )
        EarnAccountingHandler(
            core_, IAccountingToken(address(asset_)), ACCOUNTING_FIXED_A, ACCOUNTING_FIXED_B, ACCOUNTING_EXCESS
        )
    {
        token = asset_;
        venue = venue_;
        accountant = accountant_;
        queue = queue_;
        veda = VedaEngine(core_.engine());
        engineOwner = engineOwner_;
    }

    function _maxDeposit() internal pure override returns (uint256) {
        return 1e15;
    }

    /// @dev Yield and loss move the reported rate within 0.5 to 3.
    function _gain(uint256 seed) internal override returns (bool) {
        uint256 rate = accountant.rate();
        if (rate >= 3e6) return false;
        _setRate(bound(seed, rate + 1, 3e6));
        return true;
    }

    function _lose(uint256 seed) internal override returns (bool) {
        uint256 rate = accountant.rate();
        if (rate <= 5e5) return false;
        _setRate(bound(seed, 5e5, rate - 1));
        return true;
    }

    /// @dev The accountant reports again, as it does on schedule, so deposits and fee valuation stay fresh.
    function _afterWarp() internal override {
        accountant.setRate(accountant.rate());
    }

    /// @dev A deposit too small to mint a venue share is refused, and so is any deposit while the rate report is
    ///      stale; a redemption worth nothing is refused by the venue, and a request quoted no assets by the engine.
    ///      Exact withdrawals and cancellations take no engine refusal.
    function _engineAllows(bytes memory reason, Call call) internal pure override returns (bool) {
        bytes4 selector = bytes4(reason);
        if (call == Call.Deposit) {
            return selector == VedaEngine.NoVenueSharesReceived.selector
                || selector == VedaEngine.StaleAccountantRate.selector;
        }
        if (call == Call.Redeem) {
            return keccak256(reason) == keccak256(abi.encodeWithSignature("Error(string)", "MIN_ASSETS"));
        }
        if (call == Call.Request) return selector == VedaEngine.QueuedAssetsBelowMinimum.selector;
        return false;
    }

    /// @dev The accountant reports again at the same rate.
    function _report() internal {
        accountant.setRate(accountant.rate());
    }

    /// @dev Lets the rate report go stale, so requests record no fee snapshot and cancellations charge nothing until
    ///      the next report.
    function goStale() external {
        vm.warp(block.timestamp + 1 days + 1);
    }

    /// @dev Files an async request to the requester, or with keepUnit for all but one unit of its EarnShare, which can
    ///      leave a pool whose value rounds down for a cancellation to re-enter. It burns exactly the requested
    ///      EarnShare from the requester and the supply; the queued venue shares and the payout quoted for them are
    ///      worth at most the burned EarnShare's share of the assets; a fresh valuation records the fee snapshot; and
    ///      the others keep their value.
    function requestRedeem(uint256 actorSeed, uint256 shares, bool keepUnit) external {
        address actor = _actor(actorSeed);
        uint256 balance = earnShare.balanceOf(actor);
        if (balance == 0 || (keepUnit && balance == 1)) return;
        shares = keepUnit ? balance - 1 : bound(shares, 1, balance);
        _modeledCheckpoint();
        (uint256 a0, uint256 s0, uint256 c0) = _snapshot();
        Holdings memory h = _holdings(actor);
        uint256 queuedBefore = venue.balanceOf(address(queue));
        bytes memory data = abi.encode(
            VedaRedeemRequest({ assetOut: address(token), discountBps: 0, secondsToDeadline: 3600, minQueuedAssets: 1 })
        );
        vm.prank(actor);
        try core.requestRedeem(shares, data, actor) returns (bytes32 requestId) {
            uint256 venueShares = venue.balanceOf(address(queue)) - queuedBefore;
            requests.push(requestId);
            requester[requestId] = actor;
            queued[requestId] = venueShares;
            // The payout is what the queue recorded for the engine's claim, not a quote of the handler's own.
            (, OnChainWithdraw memory claim) = veda.getClaim(requestId);
            quoted[requestId] = claim.amountOfAssets;
            openRequests += 1;
            queuedVenueShares += venueShares;
            _checkRequest(requestId, h, a0, s0, shares);
        } catch (bytes memory reason) {
            _expect(reason, Call.Request);
            return;
        }
        _afterPrincipalAction(a0, s0, c0, "requestRedeem");
        _checkOthers(h, "requestRedeem");
    }

    /// @dev Cancels an open request. A cancellation is charged exactly when its request recorded a snapshot and the
    ///      valuation is fresh, and its fee matches the model. The whole re-entry, its fee included, is worth at most
    ///      the returned venue shares and represents at least their share of the active pool, less rounding, so the
    ///      returned principal never becomes the pool's yield, fresh or stale; the others keep their value.
    function cancelRedeem(uint256 seed) external {
        bytes32 requestId = _openRequest(seed);
        if (requestId == bytes32(0)) return;
        address actor = requester[requestId];
        _modeledCheckpoint();
        FeeState memory before = _feeState();
        uint256 managed = core.engineShares();
        Holdings memory h = _holdings(actor);
        IEarnFees.PendingFeeSnapshot memory snapshot = fees.pendingFeeSnapshot(requestId);
        if (snapshot.open != snapshotted[requestId]) return _fail("a request's fee snapshot opened or closed early");
        bool pendingBefore = fees.feeBaselinesPending();
        // Fees stay on under one configuration here, so a recorded snapshot is charged exactly while fresh.
        bool charged = snapshotted[requestId] && core.isFeeValuationFresh();
        vm.prank(actor);
        try core.cancelRedeem(requestId, 1) { }
        catch (bytes memory reason) {
            _expect(reason, Call.Cancel);
            return;
        }
        uint256 returned = queued[requestId];
        _close(requestId);
        (uint256 a1, uint256 s1, uint256 c1) = _snapshot();
        uint256 balance = earnShare.balanceOf(actor);
        if (balance < h.shares || c1 < before.totalClaimable) return _fail("cancellation took EarnShare");
        uint256 feeEarnShares = c1 - before.totalClaimable;
        uint256 reentry = balance - h.shares + feeEarnShares;
        if (s1 != before.supply + reentry) _fail("cancellation minted EarnShare beyond its re-entry");
        uint256 returnedValue = IEarnEngine(engine).valueOf(returned);
        _checkCancellationFee(snapshot, charged, before, returnedValue, reentry);
        if (before.supply != 0) {
            if (Math.mulDiv(reentry, a1, s1) > returnedValue) {
                _fail("cancellation re-entered more than the returned shares were worth");
            }
            // The re-entry rounds down to whole EarnShare, and a charged one is priced at the floored values of the
            // pool and the returned shares, which costs at most a few engine shares more.
            if ((managed + returned) * before.supply > (s1 + 1) * managed + 4 * before.supply) {
                _fail("cancellation re-entered less than the returned shares represent");
            }
        }
        _checkPrice(before.assets, before.supply, 0, "cancelRedeem");
        _checkOthers(h, "cancelRedeem");
        _checkReturnedPrincipal(before, pendingBefore);
    }

    /// @dev Settles an open request through the queue and the engine owner's recovery path. The requester receives
    ///      the queued payout and the active pool is untouched.
    function settle(uint256 seed) external {
        bytes32 requestId = _openRequest(seed);
        if (requestId == bytes32(0)) return;
        address actor = requester[requestId];
        (uint256 a0, uint256 s0,) = _snapshot();
        Holdings memory h = _holdings(actor);
        uint256 payout = quoted[requestId];
        queue.solveExternally(requestId, token, SOLVER);
        bytes32[] memory ids = new bytes32[](1);
        ids[0] = requestId;
        vm.prank(engineOwner);
        try veda.recoverExternalSettlement(ids) { }
        catch (bytes memory reason) {
            _record(reason);
            return;
        }
        _close(requestId);
        if (asset.balanceOf(actor) != h.cash + payout) _fail("settlement paid another amount");
        (uint256 a1, uint256 s1,) = _snapshot();
        if (a1 != a0 || s1 != s0) _fail("settlement moved the active pool");
        _checkOthers(h, "settle");
    }

    /// @dev The request burned exactly `shares` from the requester and the supply. Its queued venue shares and the
    ///      payout quoted for them are worth at most that EarnShare's share of the assets before it. A fresh valuation
    ///      records a snapshot of the mark and the grown target for the burned EarnShare, rounded up; a stale one none.
    function _checkRequest(bytes32 requestId, Holdings memory h, uint256 a0, uint256 s0, uint256 shares) private {
        uint256 balance = earnShare.balanceOf(h.actor);
        if (balance > h.shares || h.shares - balance != shares) _fail("request burned another amount of EarnShare");
        if (core.totalEarnShares() != s0 - shares) _fail("request lowered the supply by another amount");
        uint256 worth = Math.mulDiv(a0, shares, s0, Math.Rounding.Ceil);
        if (IEarnEngine(engine).valueOf(queued[requestId]) > worth || quoted[requestId] > worth) {
            _fail("request queued more than the burned EarnShare was worth");
        }
        bool fresh = core.isFeeValuationFresh();
        snapshotted[requestId] = fresh;
        IEarnFees.PendingFeeSnapshot memory snapshot = fees.pendingFeeSnapshot(requestId);
        if (snapshot.open != fresh) return _fail("request recorded a fee snapshot otherwise than its valuation");
        if (!fresh) return;
        FeeState memory s = _feeState();
        if (
            snapshot.burnedEarnShares != shares || snapshot.requestedAt != block.timestamp
                || snapshot.highWaterValue != Math.mulDiv(s.mark, shares, valueScale, Math.Rounding.Ceil)
                || snapshot.targetValue
                    != Math.mulDiv(_targetAt(s.base, s.startedAt), shares, valueScale, Math.Rounding.Ceil)
        ) {
            _fail("request's fee snapshot differs from the model");
        }
    }

    /// @dev A charged cancellation mints the modeled fee share of the re-entry to each recipient and carries each
    ///      slot's remainder as the model does, which the fee ledger records. One that is uncharged, or charged on no
    ///      growth, credits nothing and leaves every remainder as it was.
    function _checkCancellationFee(
        IEarnFees.PendingFeeSnapshot memory snapshot,
        bool charged,
        FeeState memory before,
        uint256 returnedValue,
        uint256 reentry
    ) private {
        Model memory m;
        if (charged) m = _cancellationModel(snapshot, returnedValue, reentry, before.remainders);
        if (fees.totalClaimableEarnShares() != before.totalClaimable + m.feeEarnShares) {
            _fail("cancellation fee EarnShare differs from the model");
        }
        for (uint256 i = 0; i < 3; i++) {
            if (fees.claimableEarnShares(recipients[i]) != before.claimable[i] + m.earnShares[i]) {
                _fail("a recipient's cancellation fee EarnShare differs from the model");
            }
        }
        if (m.charges) return _ledger(m, before);
        uint256[3] memory remainders = _remainders();
        for (uint256 i = 0; i < 3; i++) {
            if (remainders[i] != before.remainders[i]) _fail("cancellation moved a fee remainder it did not charge");
        }
    }

    /// @dev With no yield since, the returned principal leaves nothing for the next fresh checkpoint to charge. After
    ///      a fresh cancellation, which restarts the baselines at the pooled value, the next checkpoint moves no fee
    ///      state. A stale one leaves the mark and target as they were before it, and marks the baselines pending only
    ///      when it reopens an empty pool with fees on; the accountant then reports again at the same rate, and the
    ///      fresh checkpoint must match the model; the state is then restored so the report stays stale.
    function _checkReturnedPrincipal(FeeState memory before, bool pendingBefore) private {
        if (!core.isFeeValuationFresh()) {
            FeeState memory s = _feeState();
            if (s.mark != before.mark || s.base != before.base || s.startedAt != before.startedAt) {
                _fail("stale cancellation moved the fee baselines");
            }
            if (fees.feeBaselinesPending() != (pendingBefore || (before.supply == 0 && fees.feesActive()))) {
                _fail("stale cancellation set the pending baselines otherwise than the model");
            }
            uint256 state = vm.snapshotState();
            string memory prior = violation;
            _report();
            _modeledCheckpoint();
            string memory found = bytes(prior).length == 0 ? violation : "";
            vm.revertToStateAndDelete(state);
            if (bytes(found).length != 0) _fail(string.concat("after a stale cancellation, ", found));
            return;
        }
        FeeState memory s = _feeState();
        _modeledCheckpoint();
        FeeState memory t = _feeState();
        bool moved = t.mark != s.mark || t.totalClaimable != s.totalClaimable;
        for (uint256 i = 0; i < 3; i++) {
            moved = moved || t.remainders[i] != s.remainders[i] || t.claimable[i] != s.claimable[i];
        }
        if (moved) _fail("cancellation left returned principal chargeable");
    }

    /// @dev Moves the reported rate and tops up the venue so every venue share can exit at it.
    function _setRate(uint256 rate) private {
        accountant.setRate(rate);
        uint256 owed = Math.mulDiv(venue.totalSupply(), rate, 1e6, Math.Rounding.Ceil);
        uint256 held = token.balanceOf(address(venue));
        if (owed > held) token.mint(address(venue), owed - held);
    }

    function _remainders() private view returns (uint256[3] memory remainders) {
        uint64 configId = fees.currentFeeConfigId();
        remainders = [fees.feeRemainder(configId, 0), fees.feeRemainder(configId, 1), fees.feeRemainder(configId, 4)];
    }

    function _close(bytes32 requestId) private {
        requester[requestId] = address(0);
        openRequests -= 1;
        queuedVenueShares -= queued[requestId];
    }

    function _openRequest(uint256 seed) private view returns (bytes32) {
        uint256 count = requests.length;
        if (count == 0) return bytes32(0);
        uint256 start = seed % count;
        for (uint256 i = 0; i < count; i++) {
            bytes32 requestId = requests[(start + i) % count];
            if (requester[requestId] != address(0)) return requestId;
        }
        return bytes32(0);
    }
}

/// @dev Records each request's payout at the accountant's rate, as Veda's queue does with no discount, rather than one
///      asset per share, so a payout of the share count shows.
contract RatedMockQueue is MockQueue {
    constructor(MockBoringVault vault_, MockAccountant accountant_) MockQueue(vault_, accountant_) { }

    function requestOnChainWithdraw(address assetOut, uint128 shares, uint16 discountBps, uint24 secondsToDeadline)
        public
        override
        returns (bytes32 requestId)
    {
        bytes32 filed = super.requestOnChainWithdraw(assetOut, shares, discountBps, secondsToDeadline);
        OnChainWithdraw memory r = _built[filed];
        delete _built[filed];
        isActive[filed] = false;
        // At most three assets per share here, so the quote fits.
        // forge-lint: disable-next-line(unsafe-typecast)
        r.amountOfAssets = uint128(uint256(shares) * accountant.getRate() / 10 ** boringVault.decimals());
        requestId = keccak256(abi.encode(r));
        _built[requestId] = r;
        isActive[requestId] = true;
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
        _target(handler_, exactWithdraw, new bytes4[](0));
    }

    /// @param extra The engine handler's own actions.
    function _target(EarnAccountingHandler handler_, bool exactWithdraw, bytes4[] memory extra) internal {
        handler = handler_;
        core = handler_.core();
        fees = handler_.fees();
        earnShare = handler_.earnShare();
        bytes4[] memory all = new bytes4[](12);
        all[0] = EarnAccountingHandler.deposit.selector;
        all[1] = EarnAccountingHandler.redeem.selector;
        all[2] = EarnAccountingHandler.roundTripRedeem.selector;
        all[3] = EarnAccountingHandler.contribute.selector;
        all[4] = EarnAccountingHandler.gain.selector;
        all[5] = EarnAccountingHandler.lose.selector;
        all[6] = EarnAccountingHandler.warp.selector;
        all[7] = EarnAccountingHandler.checkpoint.selector;
        all[8] = EarnAccountingHandler.claim.selector;
        all[9] = EarnAccountingHandler.exitInTurn.selector;
        all[10] = EarnAccountingHandler.withdrawExact.selector;
        all[11] = EarnAccountingHandler.roundTripWithdraw.selector;
        uint256 count = exactWithdraw ? 12 : 10;
        bytes4[] memory selectors = new bytes4[](count + extra.length);
        for (uint256 i = 0; i < count; i++) {
            selectors[i] = all[i];
        }
        for (uint256 i = 0; i < extra.length; i++) {
            selectors[count + i] = extra[i];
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

    /// @dev A redeem whose rounding lifts value past waiting accrual charges its fee to an entrant that arrived
    ///      with it, which the model allows up to one step per EarnShare.
    function testRedeemChargingWaitingAccrualStaysWithinTheModel() public {
        ProportionalAccountingHandler h = ProportionalAccountingHandler(address(handler));
        h.deposit(1.1e24, 1e18 + 1);
        h.gain(10_780);
        h.deposit(3799, 151e18);
        // Actor seed 662 picks the handler's third actor.
        address redeemer = makeAddr("actor2");
        uint256 balance = earnShare.balanceOf(redeemer);
        h.redeem(662, 2485);
        assertEq(handler.violation(), "");
        // The redeem ran and lifted the waiting accrual past one step, so the next checkpoint charges it.
        assertEq(earnShare.balanceOf(redeemer), balance - 2485);
        assertGt(fees.previewAccruedFees().totalFeeEarnShares, 0);
    }

    /// @dev The last holder's full exit leaves no supply, and the handler still checks it.
    function testLastHolderFullExitIsChecked() public {
        ProportionalAccountingHandler h = ProportionalAccountingHandler(address(handler));
        h.deposit(0, 1e18);
        address holder = makeAddr("actor0");
        h.redeem(0, earnShare.balanceOf(holder));
        assertEq(handler.violation(), "");
        assertEq(earnShare.balanceOf(holder), 0);
        assertEq(core.totalEarnShares(), 0);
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

contract ERC4626EngineAccountingInvariantTest is EarnAccountingInvariantBase {
    function setUp() public {
        CoreMockToken asset = new CoreMockToken("USD", "USD", 6);
        CoreMockToken share = new CoreMockToken("Earn USD", "eUSD", 6);
        Simple4626Vault venue = new Simple4626Vault(address(asset), "Venue USD", "vUSD", 6);
        ERC4626Engine engine = new ERC4626Engine(IERC4626Vault(address(venue)), address(this), "", "");
        EarnVault vault = EarnVaultTestDeployer.deploy(
            address(engine),
            address(share),
            ACCOUNTING_OPERATOR,
            accountingFeeConfig(ACCOUNTING_FIXED_A, ACCOUNTING_FIXED_B, ACCOUNTING_EXCESS)
        );
        engine.initializeEarnVault(address(vault));
        _target(new ERC4626AccountingHandler(vault, asset, venue));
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

contract VedaEngineAccountingInvariantTest is EarnAccountingInvariantBase {
    MockBoringVault private venue;
    MockQueue private queue;
    VedaAccountingHandler private vedaHandler;

    function setUp() public {
        vm.warp(1_800_000_000);
        MockAsset asset = new MockAsset();
        venue = new MockBoringVault(address(asset), 6);
        MockAccountant accountant = new MockAccountant(venue, address(asset));
        MockTeller teller = new MockTeller(venue, accountant, address(asset));
        queue = new RatedMockQueue(venue, accountant);
        VedaPeripheryRegistry registry = new VedaPeripheryRegistry(IBoringVault(address(venue)), address(asset));
        registry.setVedaPeriphery(
            ITeller(address(teller)), IBoringQueue(address(queue)), IAccountant(address(accountant))
        );
        VedaEngine engine =
            new VedaEngine(IVedaPeripheryRegistry(address(registry)), address(this), 1 days, "Veda USD", "vUSD");
        registry.bindEngine(address(engine));
        CoreMockToken share = new CoreMockToken("Earn USD", "eUSD", 6);
        EarnVault vault = EarnVaultTestDeployer.deploy(
            address(engine),
            address(share),
            ACCOUNTING_OPERATOR,
            accountingFeeConfig(ACCOUNTING_FIXED_A, ACCOUNTING_FIXED_B, ACCOUNTING_EXCESS)
        );
        engine.initializeEarnVault(address(vault));
        // The handler settles requests through the engine owner's recovery path.
        vedaHandler = new VedaAccountingHandler(vault, asset, venue, accountant, queue, address(this));
        bytes4[] memory extra = new bytes4[](4);
        extra[0] = VedaAccountingHandler.requestRedeem.selector;
        extra[1] = VedaAccountingHandler.cancelRedeem.selector;
        extra[2] = VedaAccountingHandler.settle.selector;
        extra[3] = VedaAccountingHandler.goStale.selector;
        _target(vedaHandler, true, extra);
    }

    /// @dev A round trip that leaves a worthless EarnShare defers the baselines, and the contribution's own checkpoint
    ///      initializes them without a fee, which the handler models from the state before the contribution.
    function testContributionInitializingPendingBaselinesIsChecked() public {
        vedaHandler.lose(3330);
        vedaHandler.roundTripWithdraw(151e18, 0, 2739);
        assertTrue(fees.feeBaselinesPending());
        vedaHandler.contribute(105781608601039242097552185, 0);
        assertEq(handler.violation(), "");
        assertFalse(fees.feeBaselinesPending());
        assertEq(fees.totalClaimableEarnShares(), 0);
    }

    /// @dev Open requests stay backed: the queue holds exactly the venue shares they queued.
    function invariant_queueHoldsOpenRequestShares() public view {
        assertEq(venue.balanceOf(address(queue)), vedaHandler.queuedVenueShares());
        assertEq(core.openRedeemRequestCount(), vedaHandler.openRequests());
    }
}
