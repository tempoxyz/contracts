// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

import { Test } from "forge-std/Test.sol";
import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";
import { EarnFees } from "../../../src/earn/core/EarnFees.sol";
import { EarnVault } from "../../../src/earn/core/EarnVault.sol";
import {
    ExcessReturnFee,
    FeeConfig,
    FeePreview,
    FixedFeeRecipient
} from "../../../src/interfaces/earn/EarnFeeTypes.sol";
import { IEarnFees } from "../../../src/interfaces/earn/IEarnFees.sol";
import { IEarnEngine } from "../../../src/interfaces/earn/engines/IEarnEngine.sol";

interface IAccountingToken {
    function approve(address spender, uint256 value) external returns (bool);
    function balanceOf(address account) external view returns (uint256);
    function mint(address to, uint256 value) external;
}

/// @dev The fee terms every accounting handler runs under: two fixed recipients and an excess-return recipient, so
///      fee EarnShare is split across three allocations.
function accountingFeeConfig(address fixedA, address fixedB, address excess) pure returns (FeeConfig memory config) {
    config.fixedFeeCount = 2;
    config.fixedFees[0] = FixedFeeRecipient({ account: fixedA, rateBps: 1_000 });
    config.fixedFees[1] = FixedFeeRecipient({ account: fixedB, rateBps: 500 });
    config.excess =
        ExcessReturnFee({ enabled: true, account: excess, annualTargetRateBps: 500, excessFeeRateBps: 2_000 });
}

/// @dev A stateful handler with several depositors over a real EarnVault and EarnFees. Every action that reaches the
///      vault first runs an explicit fee checkpoint that it checks against a reference model of the fee math written
///      here, until it charges nothing, so the vault's own checkpoints inside the action find nothing more to charge
///      (a contribution's checkpoint after it is modeled too). Violations are recorded
///      rather than reverted, since the invariant runner discards handler reverts.
abstract contract EarnAccountingHandler is Test {
    uint256 internal constant BPS = 10_000;
    uint256 internal constant YEAR = 365 days;
    uint256 internal constant VALUE_PRECISION = 1e18;
    uint16 internal constant FIXED_A_BPS = 1_000;
    uint16 internal constant FIXED_B_BPS = 500;
    uint16 internal constant TARGET_BPS = 500;
    uint16 internal constant EXCESS_BPS = 2_000;

    EarnVault public immutable core;
    EarnFees public immutable fees;
    IAccountingToken public immutable asset;
    IAccountingToken public immutable earnShare;
    address public immutable engine;
    uint256 public immutable valueScale;

    address[3] internal actors;
    /// @dev Fee recipients in allocation order: fixed slot 0, fixed slot 1, then the excess slot.
    address[3] public recipients;

    /// @dev Exact fee owed per remainder slot (0 and 1 fixed, 4 excess), in asset units times BPS, and the whole fee
    ///      assets charged to it, summed over every checkpoint and charged cancellation of the one configuration this
    ///      handler runs.
    uint256[5] public owedBps;
    uint256[5] public chargedAssets;

    /// @dev The first recorded violation; empty while none.
    string public violation;
    uint256 public roundTrips;
    uint256 public chargingCheckpoints;

    /// @dev The vault call an action reverted in, which decides the engine errors it may revert with.
    enum Call {
        Deposit,
        Redeem,
        Withdraw,
        Request,
        Cancel
    }

    struct Model {
        bool charges;
        uint256 accrual;
        uint256[3] feeAssets;
        uint256[3] slotOwedBps;
        bool capped;
        uint256 totalFeeAssets;
        uint256 feeEarnShares;
        uint256[3] earnShares;
    }

    /// @dev An actor's balances before an action, and every actor's EarnShare and its redemption quote.
    struct Holdings {
        address actor;
        uint256 cash;
        uint256 shares;
        uint256[3] balances;
        uint256[3] values;
    }

    struct FeeState {
        bool pending;
        uint256 supply;
        uint256 assets;
        uint256 mark;
        uint256 base;
        uint256 startedAt;
        uint256[3] remainders;
        uint256[3] claimable;
        uint256 totalClaimable;
    }

    constructor(EarnVault core_, IAccountingToken asset_, address fixedA, address fixedB, address excess) {
        core = core_;
        fees = EarnFees(core_.earnFees());
        asset = asset_;
        earnShare = IAccountingToken(core_.earnShare());
        engine = core_.engine();
        valueScale = fees.earnShareScale() * VALUE_PRECISION;
        recipients = [fixedA, fixedB, excess];
        for (uint256 i = 0; i < 3; i++) {
            actors[i] = makeAddr(string.concat("actor", vm.toString(i)));
            vm.startPrank(actors[i]);
            asset_.approve(address(core_), type(uint256).max);
            earnShare.approve(address(core_), type(uint256).max);
            vm.stopPrank();
        }
    }

    // Engine hooks.

    function _maxDeposit() internal view virtual returns (uint256);
    function _gain(uint256 seed) internal virtual returns (bool);
    function _lose(uint256 seed) internal virtual returns (bool);
    function _afterWarp() internal virtual { }
    /// @dev Engine errors a vault call may revert with: rejected or unpriceable amounts and the like. Deposits cover
    ///      contributions and absorbed rewards, which also enter backing.
    function _engineAllows(bytes memory reason, Call call) internal view virtual returns (bool);

    /// @dev Whether the engine may refuse to quote an exact withdrawal of a valid amount, which skips the action.
    function _engineRefusesQuote(bytes memory) internal view virtual returns (bool) {
        return false;
    }

    /// @dev Assets an exit may pay above the floored value of the engine shares it redeems, such as a venue's carried
    ///      rounding credit. Zero unless an engine says otherwise.
    function _exitSlack() internal view virtual returns (uint256) {
        return 0;
    }

    /// @dev Assets an atomic deposit and exit may return above the deposit, read before it: value the engine holds
    ///      for no one or a venue's carried rounding credit. Zero unless an engine says otherwise.
    function _roundTripSlack() internal view virtual returns (uint256) {
        return 0;
    }

    // Actions.

    function deposit(uint256 actorSeed, uint256 assets) external {
        address actor = _actor(actorSeed);
        assets = bound(assets, 1, _maxDeposit());
        _modeledCheckpoint();
        (uint256 a0, uint256 s0, uint256 c0) = _snapshot();
        uint256 slack = _roundTripSlack();
        Holdings memory h = _holdings(actor);
        asset.mint(actor, assets);
        vm.prank(actor);
        try core.deposit(assets, actor, 1) { }
        catch (bytes memory reason) {
            _expect(reason, Call.Deposit);
            return;
        }
        _afterPrincipalAction(a0, s0, c0, "deposit");
        uint256 balance = earnShare.balanceOf(actor);
        if (balance < h.shares) return _fail("deposit took the depositor's EarnShare");
        // The EarnShare minted is worth at most the deposit at the value per EarnShare after it.
        (uint256 a1, uint256 s1,) = _snapshot();
        if (Math.mulDiv(balance - h.shares, a1, s1) > assets + slack) {
            _fail("deposit minted EarnShare worth more than the deposit");
        }
        _checkOthers(h, "deposit");
    }

    function redeem(uint256 actorSeed, uint256 shares) external {
        address actor = _actor(actorSeed);
        uint256 balance = earnShare.balanceOf(actor);
        if (balance == 0) return;
        shares = bound(shares, 1, balance);
        _modeledCheckpoint();
        (uint256 a0, uint256 s0, uint256 c0) = _snapshot();
        Holdings memory h = _holdings(actor);
        vm.prank(actor);
        try core.redeem(shares, actor, 1) { }
        catch (bytes memory reason) {
            _expect(reason, Call.Redeem);
            return;
        }
        _afterPrincipalAction(a0, s0, c0, "redeem");
        _checkExit(h, a0, s0, "redeem");
        _checkOthers(h, "redeem");
    }

    function withdrawExact(uint256 actorSeed, uint256 assets) external {
        address actor = _actor(actorSeed);
        uint256 balance = earnShare.balanceOf(actor);
        if (balance == 0) return;
        _modeledCheckpoint();
        uint256 maxAssets = _previewRedeem(balance);
        if (maxAssets == 0) return;
        assets = bound(assets, 1, maxAssets);
        if (!_quotable(assets)) return;
        (uint256 a0, uint256 s0, uint256 c0) = _snapshot();
        Holdings memory h = _holdings(actor);
        vm.prank(actor);
        try core.withdrawExact(assets, actor, balance) { }
        catch (bytes memory reason) {
            _expect(reason, Call.Withdraw);
            return;
        }
        _afterPrincipalAction(a0, s0, c0, "withdrawExact");
        _checkExit(h, a0, s0, "withdrawExact");
        _checkOthers(h, "withdrawExact");
    }

    /// @dev Deposits and redeems exactly the EarnShare minted, in one transaction with no yield between.
    function roundTripRedeem(uint256 actorSeed, uint256 assets) external {
        address actor = _actor(actorSeed);
        assets = bound(assets, 1, _maxDeposit());
        _modeledCheckpoint();
        uint256 slack = _roundTripSlack();
        asset.mint(actor, assets);
        uint256 cashBefore = asset.balanceOf(actor);
        uint256 minted = _tryDeposit(actor, assets);
        if (minted == 0) return;
        _modeledCheckpoint();
        vm.prank(actor);
        try core.redeem(minted, actor, 1) { }
        catch (bytes memory reason) {
            _expect(reason, Call.Redeem);
            return;
        }
        _checkRoundTrip(cashBefore, slack, actor, "redeem round trip");
    }

    /// @dev Deposits, withdraws as much of the deposit as the minted EarnShare covers, and redeems the rest.
    function roundTripWithdraw(uint256 actorSeed, uint256 assets, uint256 fraction) external {
        address actor = _actor(actorSeed);
        assets = bound(assets, 1, _maxDeposit());
        _modeledCheckpoint();
        uint256 slack = _roundTripSlack();
        asset.mint(actor, assets);
        uint256 cashBefore = asset.balanceOf(actor);
        uint256 sharesBefore = earnShare.balanceOf(actor);
        uint256 minted = _tryDeposit(actor, assets);
        if (minted == 0) return;
        _modeledCheckpoint();
        uint256 quoted = _previewRedeem(minted);
        uint256 target = quoted == 0 ? 0 : bound(fraction, 1, quoted);
        if (target != 0 && _quotable(target)) {
            vm.prank(actor);
            try core.withdrawExact(target, actor, minted) { }
            catch (bytes memory reason) {
                _expect(reason, Call.Withdraw);
                return;
            }
        }
        uint256 left = earnShare.balanceOf(actor) - sharesBefore;
        if (left != 0) {
            _modeledCheckpoint();
            vm.prank(actor);
            try core.redeem(left, actor, 1) { }
            catch (bytes memory reason) {
                // The leftover may be worth nothing, which the vault refuses to redeem.
                _expect(reason, Call.Redeem);
            }
        }
        _checkRoundTrip(cashBefore, slack, actor, "withdraw round trip");
    }

    function contribute(uint256 actorSeed, uint256 assets) external {
        if (core.totalEarnShares() == 0) return;
        address actor = _actor(actorSeed);
        assets = bound(assets, 1, _maxDeposit() / 100 + 1);
        _modeledCheckpoint();
        FeeState memory before = _feeState();
        (uint256 a0, uint256 s0,) = _snapshot();
        Holdings memory h = _holdings(actor);
        asset.mint(actor, assets);
        vm.prank(actor);
        try core.contribute(assets) { }
        catch (bytes memory reason) {
            _expect(reason, Call.Deposit);
            return;
        }
        uint256 feeEarnShares = _checkRewardCheckpoint(before);
        _checkPrice(a0, s0, feeEarnShares, "contribute");
        // Its checkpoint may charge fees on accrual already waiting above the mark as well as on the contribution;
        // {_compare} checks that fee, so the others are valued before it.
        _checkOthersBeforeFees(h, feeEarnShares, "contribute");
    }

    /// @dev Recognizes engine shares already sent to the vault's engine as a reward, with the checkpoint after it
    ///      modeled as for a contribution.
    function _absorb(uint256 engineShares_) internal {
        if (core.totalEarnShares() == 0) return;
        _modeledCheckpoint();
        FeeState memory before = _feeState();
        (uint256 a0, uint256 s0,) = _snapshot();
        try core.absorbEngineShareSurplus(engineShares_) { }
        catch (bytes memory reason) {
            _expect(reason, Call.Deposit);
            return;
        }
        _checkPrice(a0, s0, _checkRewardCheckpoint(before), "absorb");
    }

    function gain(uint256 seed) external {
        _gain(seed);
    }

    /// @dev A loss is reconciled by the next checkpoint, which runs here so the anchor never trails custody.
    function lose(uint256 seed) external {
        if (_lose(seed)) _modeledCheckpoint();
    }

    function warp(uint256 elapsed) external {
        vm.warp(block.timestamp + bound(elapsed, 1, 120 days));
        _afterWarp();
    }

    function checkpoint() external {
        _modeledCheckpoint();
    }

    function claim(uint256 recipientSeed, uint256 amount) external {
        address recipient = recipients[recipientSeed % 3];
        uint256 claimable = fees.claimableEarnShares(recipient);
        if (claimable == 0) return;
        amount = bound(amount, 1, claimable);
        uint256 totalBefore = fees.totalClaimableEarnShares();
        uint256 heldBefore = earnShare.balanceOf(recipient);
        vm.prank(recipient);
        // The amount is within the recipient's recorded claim, so any revert is unexpected.
        try fees.claim(recipient, amount) { }
        catch (bytes memory reason) {
            _record(reason);
            return;
        }
        if (fees.totalClaimableEarnShares() != totalBefore - amount) _fail("claim moved the total by another amount");
        if (fees.claimableEarnShares(recipient) != claimable - amount) {
            _fail("claim moved the claim by another amount");
        }
        if (earnShare.balanceOf(recipient) != heldBefore + amount) _fail("claim paid another amount");
    }

    /// @dev Every holder exits in turn, the fee recipients after claiming, from a checkpoint that leaves nothing to
    ///      charge; the state is then restored. Each is paid at least its share of the assets before the first exit,
    ///      less one engine share's value and a unit, as earlier exits round in favor of those who stay; together they
    ///      are paid at most those assets plus the engine's exit slack per exit.
    function exitInTurn() external {
        uint256 state = vm.snapshotState();
        string memory shortfall = _exitInTurn();
        vm.revertToStateAndDelete(state);
        if (bytes(shortfall).length != 0) _fail(shortfall);
    }

    function _exitInTurn() internal returns (string memory) {
        bytes memory refused = _settleFees();
        // A fee too large to mint refuses every checkpoint and exit, which the checkpoint and redeem actions accept.
        if (_anchorCeiling(refused)) return "";
        if (refused.length != 0) return string.concat("a checkpoint before exiting reverted ", vm.toString(refused));
        address[6] memory holders = [actors[0], actors[1], actors[2], recipients[0], recipients[1], recipients[2]];
        for (uint256 i = 0; i < 3; i++) {
            uint256 claimable = fees.claimableEarnShares(recipients[i]);
            vm.startPrank(recipients[i]);
            earnShare.approve(address(core), type(uint256).max);
            if (claimable != 0) {
                try fees.claim(recipients[i], claimable) { }
                catch (bytes memory reason) {
                    vm.stopPrank();
                    return string.concat("a recipient could not claim its whole fee EarnShare ", vm.toString(reason));
                }
            }
            vm.stopPrank();
        }
        if (core.totalEarnShares() == 0) return "";
        uint256 assets = core.totalAssets();
        uint256 unit = IEarnEngine(engine).valueOf(1) + 1;
        uint256 slack = _exitSlack();
        uint256 paidTotal;
        for (uint256 i = 0; i < 6; i++) {
            uint256 balance = earnShare.balanceOf(holders[i]);
            if (balance == 0) continue;
            // Earlier exits round in the vault's favor, which can lift waiting accrual to a chargeable step, so each
            // holder is owed its share after the fee that charges, which the fee model checks elsewhere.
            refused = _settleFees();
            if (_anchorCeiling(refused)) return "";
            if (refused.length != 0) {
                return string.concat("a checkpoint between exits reverted ", vm.toString(refused));
            }
            uint256 owed = Math.mulDiv(core.totalAssets(), balance, core.totalEarnShares());
            uint256 cashBefore = asset.balanceOf(holders[i]);
            vm.prank(holders[i]);
            try core.redeem(balance, holders[i], 1) { }
            catch (bytes memory reason) {
                // A redeem whose own checkpoint would mint past the anchor's limit is accepted only when an explicit
                // checkpoint is refused too.
                if (_anchorCeiling(reason) && _anchorCeiling(_settleFees())) return "";
                // Only a balance worth about nothing may be refused.
                if (!_allowed(reason, Call.Redeem) || owed > unit) {
                    return string.concat("a holder could not exit ", vm.toString(reason));
                }
                continue;
            }
            uint256 paid = asset.balanceOf(holders[i]) - cashBefore;
            if (paid + unit < owed) return "a holder exiting in turn was paid less than its share";
            paidTotal += paid;
        }
        if (paidTotal > assets + slack * 6) return "holders exiting in turn were paid more than the vault held";
        return "";
    }

    /// @dev Checkpoints until one charges nothing, so the next action's own checkpoint charges nothing either.
    ///      Returns the reason the vault refused a checkpoint, empty when it refused none.
    function _settleFees() internal returns (bytes memory refused) {
        for (uint256 i = 0; i < 4; i++) {
            try core.accrueFees() returns (uint256, uint256 feeEarnShares) {
                if (feeEarnShares == 0) return "";
            } catch (bytes memory reason) {
                return reason;
            }
        }
    }

    /// @dev Whether the vault refused a call because its fee mint would push EarnShare past the anchor's limit.
    function _anchorCeiling(bytes memory reason) internal pure returns (bool) {
        return reason.length >= 4 && bytes4(reason) == EarnVault.ExceedsMaxEarnShares.selector;
    }

    // Checks.

    /// @dev Runs one explicit checkpoint and checks it against the model: the accrual, each slot's fee with its
    ///      carried remainder, the fee EarnShare minted and each recipient's credit, the moved high-water mark, and
    ///      that the post-fee value per EarnShare stays at or above the old mark.
    ///      A charging checkpoint can leave a little chargeable accrual behind (fee EarnShare rounds down, so the
    ///      holders keep a fraction of the fee's value), so it repeats until a checkpoint charges nothing.
    function _modeledCheckpoint() internal {
        for (uint256 i = 0; i < 4; i++) {
            if (!_modeledCheckpointOnce()) return;
        }
    }

    function _modeledCheckpointOnce() internal returns (bool charged) {
        FeeState memory s = _feeState();
        uint256 previewShares = fees.previewAccruedFees().totalFeeEarnShares;
        bool modeled = s.supply != 0 && !s.pending && fees.feesActive() && core.isFeeValuationFresh();
        try core.accrueFees() returns (uint256, uint256 feeEarnShares) {
            if (feeEarnShares != previewShares) _fail("checkpoint minted other fee EarnShare than previewed");
            if (modeled) return _compare(_model(s), s, feeEarnShares);
            if (fees.totalClaimableEarnShares() != s.totalClaimable) _fail("unmodeled checkpoint charged fees");
        } catch (bytes memory reason) {
            if (bytes4(reason) != EarnVault.ExceedsMaxEarnShares.selector) _record(reason);
        }
    }

    function _compare(Model memory m, FeeState memory s, uint256 feeEarnShares) internal returns (bool) {
        if (!m.charges) {
            if (feeEarnShares != 0 || fees.totalClaimableEarnShares() != s.totalClaimable) {
                _fail("checkpoint charged accrual the model leaves waiting");
            }
            if (fees.highWaterMark() != s.mark) _fail("non-charging checkpoint moved the high-water mark");
            _checkWaitingTarget(s);
            return false;
        }
        if (feeEarnShares != m.feeEarnShares) _fail("fee EarnShare differs from the model");
        for (uint256 i = 0; i < 3; i++) {
            uint256 claimable = fees.claimableEarnShares(recipients[i]);
            if (claimable < s.claimable[i] || claimable - s.claimable[i] != m.earnShares[i]) {
                _fail("a recipient's fee EarnShare differs from the model");
            }
        }
        if (fees.totalClaimableEarnShares() != s.totalClaimable + feeEarnShares) {
            _fail("total claimable moved by other than the fee EarnShare minted");
        }
        _ledger(m, s);
        _checkMark(m, s, feeEarnShares);
        chargingCheckpoints += 1;
        return true;
    }

    /// @dev Each slot's whole fee assets plus its carried remainder equal the exact fee owed to it, so the rounding
    ///      never charges ahead of the exact fee: the carry is only ever a debt to the recipient below one unit.
    function _ledger(Model memory m, FeeState memory s) internal {
        uint64 configId = fees.currentFeeConfigId();
        uint8[3] memory slots = [0, 1, 4];
        for (uint256 i = 0; i < 3; i++) {
            owedBps[slots[i]] += m.slotOwedBps[i];
            chargedAssets[slots[i]] += m.feeAssets[i];
            uint256 remainder = fees.feeRemainder(configId, slots[i]);
            if (chargedAssets[slots[i]] * BPS > owedBps[slots[i]]) _fail("a slot was charged more than its exact fee");
            if (remainder != s.remainders[i] + m.slotOwedBps[i] - m.feeAssets[i] * BPS) {
                _fail("a slot's carried remainder differs from the model");
            }
            if (!m.capped && remainder >= BPS) _fail("an uncapped slot carries a whole unit");
        }
    }

    function _checkMark(Model memory m, FeeState memory s, uint256 feeEarnShares) internal {
        uint256 supplyAfter = s.supply + feeEarnShares;
        uint256 mark = fees.highWaterMark();
        uint256 postFee = Math.mulDiv(s.assets, valueScale, supplyAfter, Math.Rounding.Ceil);
        // Fees never take the value per EarnShare below the high-water mark they were charged above.
        if (postFee < s.mark) _fail("fee checkpoint took the value per EarnShare below the old high-water mark");
        if (mark > postFee) _fail("high-water mark above the post-fee value");
        // The mark moves by the charged accrual: the old mark's value of the supply plus the accrual, over the
        // post-fee supply, each part rounded up, and at most the post-fee value. Accrual left uncharged stays above it.
        uint256 expectedMark = Math.mulDiv(s.mark, s.supply, supplyAfter, Math.Rounding.Ceil)
            + Math.mulDiv(m.accrual, valueScale, supplyAfter, Math.Rounding.Ceil);
        if (expectedMark > postFee) expectedMark = postFee;
        if (mark != expectedMark) _fail("high-water mark differs from the model");
        // A target grown to below the new mark restarts there, now.
        uint256 target = _targetAt(s.base, s.startedAt);
        bool restarts = mark > target;
        if (fees.targetBase() != (restarts ? mark : s.base)) _fail("target base differs from the model");
        if (fees.targetStartedAt() != (restarts ? block.timestamp : s.startedAt)) {
            _fail("target start differs from the model");
        }
    }

    /// @dev A checkpoint that charges nothing restarts the target only at a value above its grown target: the value
    ///      rounded up, settled to a whole step and at most the high-water mark. A charged cancellation can raise the
    ///      mark past the target, which a later checkpoint then restarts.
    function _checkWaitingTarget(FeeState memory s) internal {
        uint256 target = _targetAt(s.base, s.startedAt);
        uint256 value = Math.mulDiv(s.assets, valueScale, s.supply, Math.Rounding.Ceil);
        uint256 settled = value > target ? _settledValue(value, s.mark) : target;
        bool restarts = settled > target;
        if (
            fees.targetBase() != (restarts ? settled : s.base)
                || fees.targetStartedAt() != (restarts ? block.timestamp : s.startedAt)
        ) {
            _fail("non-charging checkpoint moved the target otherwise than the model");
        }
    }

    /// @dev The value per EarnShare a target may restart at: rounded up to a whole step, at most the mark.
    function _settledValue(uint256 value, uint256 mark) internal pure returns (uint256) {
        if (value >= mark) return mark;
        uint256 stepped = value - value % VALUE_PRECISION;
        if (stepped == value) return value;
        return mark - stepped <= VALUE_PRECISION ? mark : stepped + VALUE_PRECISION;
    }

    /// @dev Models the second checkpoint of a contribution: the assets after it over the supply before it. Returns
    ///      the fee EarnShare it minted.
    function _checkRewardCheckpoint(FeeState memory s) internal returns (uint256 feeEarnShares) {
        feeEarnShares = core.totalEarnShares() - s.supply;
        // A contribution can establish the first nonzero baseline and clear the pending flag.
        // That checkpoint must not treat initialization as fee-bearing growth.
        if (s.pending) {
            FeeState memory afterReward = _feeState();
            if (
                feeEarnShares != 0 || afterReward.totalClaimable != s.totalClaimable
                    || keccak256(abi.encode(afterReward.remainders)) != keccak256(abi.encode(s.remainders))
                    || keccak256(abi.encode(afterReward.claimable)) != keccak256(abi.encode(s.claimable))
            ) _fail("reward charged fees during baseline initialization");
            return feeEarnShares;
        }
        if (s.supply == 0 || !fees.feesActive() || fees.feeBaselinesPending() || !core.isFeeValuationFresh()) {
            return feeEarnShares;
        }
        s.assets = core.totalAssets();
        _compare(_model(s), s, feeEarnShares);
    }

    function _afterPrincipalAction(uint256 a0, uint256 s0, uint256 c0, string memory label) internal {
        // The action's own checkpoint follows the explicit one in the same block, so it charges nothing.
        if (fees.totalClaimableEarnShares() != c0) _fail(string.concat(label, " charged fees after a checkpoint"));
        _checkPrice(a0, s0, 0, label);
    }

    /// @dev Value per EarnShare from the vault's own views may fall only by rounding worth less than one engine share
    ///      and one asset unit across the supply after the action: the vault floors an entry's managed share count and
    ///      the engine floors its valuation. Losses are exempt, and fee checkpoints are checked against the high-water
    ///      mark instead, so fee EarnShare an action's own checkpoint minted (`feeEarnShares`) is left out. Every
    ///      action runs after a checkpoint that left nothing to charge, so its supply holds no fee it has not minted.
    function _checkPrice(uint256 a0, uint256 s0, uint256 feeEarnShares, string memory label) internal {
        if (s0 == 0) return;
        (uint256 a1, uint256 s1,) = _snapshot();
        s1 -= feeEarnShares;
        if (s1 == 0) return;
        // One engine share's value rounded up (valueOf floors it, so it may be just under) plus one asset unit.
        uint256 tolerance = IEarnEngine(engine).valueOf(1) + 2;
        if (Math.mulDiv(a1 + tolerance, s0, s1) < a0) _fail(string.concat(label, " lowered the value per EarnShare"));
    }

    /// @dev `cashBefore` is the actor's balance holding the deposit, so the trip returned more than it put in
    ///      exactly when the balance ends above it.
    function _checkRoundTrip(uint256 cashBefore, uint256 slack, address actor, string memory label) internal {
        roundTrips += 1;
        if (asset.balanceOf(actor) > cashBefore + slack) {
            _fail(string.concat(label, " returned more than the deposit"));
        }
    }

    /// @dev An exit pays at most the burned EarnShare's share of the assets before it, rounded up, plus the engine's
    ///      exit slack: the vault floors the engine shares it redeems and the engine pays at most their value, which
    ///      its valuation floors.
    ///      An exit that grows the caller's EarnShare or debits its assets is recorded rather than reverted.
    function _checkExit(Holdings memory h, uint256 a0, uint256 s0, string memory label) internal {
        uint256 shares = earnShare.balanceOf(h.actor);
        uint256 cash = asset.balanceOf(h.actor);
        if (shares > h.shares) return _fail(string.concat(label, " grew the caller's EarnShare"));
        if (cash < h.cash) return _fail(string.concat(label, " debited the caller's assets"));
        uint256 burned = h.shares - shares;
        uint256 paid = cash - h.cash;
        if (paid > Math.mulDiv(a0, burned, s0, Math.Rounding.Ceil) + _exitSlack()) {
            _fail(string.concat(label, " paid more than the burned EarnShare was worth"));
        }
    }

    /// @dev One actor's action leaves every other actor's EarnShare untouched and its redemption quote lower by at most
    ///      rounding: the quote floors the engine shares and their value, and the value per EarnShare may fall by
    ///      {_checkPrice}'s tolerance across the whole supply.
    function _checkOthers(Holdings memory h, string memory label) internal {
        uint256 pending;
        try fees.previewAccruedFees() returns (FeePreview memory accrued) {
            FeeState memory s = _feeState();
            // An exit to empty supply leaves nothing to charge.
            if (s.supply != 0) {
                Model memory m = _model(s);
                pending = accrued.totalFeeEarnShares == 0 && !m.charges ? 0 : Math.max(m.feeEarnShares, 1);
            }
        } catch (bytes memory reason) {
            // A fee too large to mint refuses every quote, which the exit check covers.
            if (bytes4(reason) != EarnVault.ExceedsMaxEarnShares.selector) _record(reason);
            return _checkOthersBeforeFees(h, 0, label);
        }
        uint256 rounding = 2 * IEarnEngine(engine).valueOf(1) + 3;
        if (pending == 0) {
            for (uint256 i = 0; i < 3; i++) {
                if (actors[i] == h.actor) continue;
                uint256 balance = earnShare.balanceOf(actors[i]);
                if (balance != h.balances[i]) _fail(string.concat(label, " moved another actor's EarnShare"));
                if (_previewRedeem(balance) + rounding < h.values[i]) {
                    _fail(string.concat(label, " lowered another actor's redemption value"));
                }
            }
            return;
        }
        // An action can lift accrual waiting below one step past it, so the quote now charges a fee the next
        // checkpoint mints. The value before that fee stays at the quote before, and the live quote is that value
        // diluted by the modeled fee EarnShare.
        _checkOthersBeforeFees(h, 0, label);
        (uint256 a1, uint256 s1,) = _snapshot();
        for (uint256 i = 0; i < 3; i++) {
            if (actors[i] == h.actor) continue;
            uint256 balance = earnShare.balanceOf(actors[i]);
            if (_previewRedeem(balance) + rounding < Math.mulDiv(balance, a1, s1 + pending)) {
                _fail(string.concat(label, " quoted another actor below its value after the pending fee"));
            }
        }
    }

    /// @dev {_checkOthers} for an action whose checkpoint minted `feeEarnShares`: each other actor's pro-rata share of
    ///      the assets over the supply without that fee EarnShare stays at or above its quote before, less rounding.
    function _checkOthersBeforeFees(Holdings memory h, uint256 feeEarnShares, string memory label) internal {
        (uint256 a1, uint256 s1,) = _snapshot();
        s1 -= feeEarnShares;
        uint256 tolerance = 2 * IEarnEngine(engine).valueOf(1) + 3;
        for (uint256 i = 0; i < 3; i++) {
            if (actors[i] == h.actor) continue;
            uint256 balance = earnShare.balanceOf(actors[i]);
            if (balance != h.balances[i]) _fail(string.concat(label, " moved another actor's EarnShare"));
            if (s1 != 0 && Math.mulDiv(balance, a1, s1) + tolerance < h.values[i]) {
                _fail(string.concat(label, " lowered another actor's redemption value"));
            }
        }
    }

    // Model.

    /// @dev The fee math from docs/earn/architecture/fees.md, computed independently: accrual above the mark at the
    ///      floored value per EarnShare, waiting until it is one value step and one asset unit; fixed fees and the
    ///      excess fee over the simple-interest target, each with its carried remainder; the fee EarnShare worth the
    ///      fee assets after the mint, split pro rata rounded down with the last nonzero allocation taking the rest.
    function _model(FeeState memory s) internal view returns (Model memory m) {
        uint256 value = Math.mulDiv(s.assets, valueScale, s.supply);
        if (value <= s.mark || value - s.mark < VALUE_PRECISION) return m;
        m = _waterfall(s.assets, s.supply, s.mark, _targetAt(s.base, s.startedAt), s.remainders);
        _split(m, s.assets, s.supply);
    }

    /// @dev A charged cancellation's fee: the waterfall on the returned value over the burned EarnShare, from the
    ///      snapshot's high-water mark and its target grown since the request, with no waiting step. Its fee EarnShare
    ///      is that fee's share of the whole re-entry, rounded down, split as a checkpoint's is.
    function _cancellationModel(
        IEarnFees.PendingFeeSnapshot memory snapshot,
        uint256 returnedValue,
        uint256 reentry,
        uint256[3] memory remainders
    ) internal view returns (Model memory m) {
        uint256 burned = snapshot.burnedEarnShares;
        uint256 mark = Math.mulDiv(snapshot.highWaterValue, valueScale, burned, Math.Rounding.Ceil);
        uint256 base = Math.mulDiv(snapshot.targetValue, valueScale, burned, Math.Rounding.Ceil);
        m = _waterfall(returnedValue, burned, mark, _targetAt(base, snapshot.requestedAt), remainders);
        if (m.totalFeeAssets == 0) return m;
        m.feeEarnShares = Math.min(Math.mulDiv(reentry, m.totalFeeAssets, returnedValue), reentry);
        _allocate(m);
    }

    /// @dev Fixed fees and the excess fee on the accrual above `mark`, each with its carried remainder.
    function _waterfall(uint256 assets, uint256 supply, uint256 mark, uint256 target, uint256[3] memory remainders)
        internal
        view
        returns (Model memory m)
    {
        uint256 value = Math.mulDiv(assets, valueScale, supply);
        if (value <= mark) return m;
        m.accrual = Math.mulDiv(value - mark, supply, valueScale);
        if (m.accrual == 0) return m;
        m.charges = true;

        m.slotOwedBps[0] = m.accrual * FIXED_A_BPS;
        m.slotOwedBps[1] = m.accrual * FIXED_B_BPS;
        m.feeAssets[0] = (m.slotOwedBps[0] + remainders[0]) / BPS;
        m.feeAssets[1] = (m.slotOwedBps[1] + remainders[1]) / BPS;
        uint256 fixedFees = m.feeAssets[0] + m.feeAssets[1];
        if (fixedFees > m.accrual) {
            // Carried units would charge the fixed fees past the accrual, so they are cut to it and leave nothing
            // for the excess fee.
            _capFixed(m, fixedFees);
            fixedFees = m.accrual;
        }

        uint256 excessBase;
        if (target < value) {
            uint256 targetAssets = Math.mulDiv(target, supply, valueScale);
            uint256 afterFixed = assets > fixedFees ? assets - fixedFees : 0;
            excessBase = afterFixed > targetAssets ? afterFixed - targetAssets : 0;
        }
        if (excessBase > m.accrual - fixedFees) excessBase = m.accrual - fixedFees;
        m.slotOwedBps[2] = excessBase * EXCESS_BPS;
        m.feeAssets[2] = (m.slotOwedBps[2] + remainders[2]) / BPS;

        m.totalFeeAssets = fixedFees + m.feeAssets[2];
        if (m.totalFeeAssets > m.accrual) m.totalFeeAssets = m.accrual;
    }

    /// @dev Cuts the two fixed fees to the accrual by largest remainder: each takes its proportional share rounded
    ///      down, and the unit left over goes to the slot with the larger fractional part (the later slot on a tie)
    ///      that was cut. The unpaid units stay in each slot's remainder, which {_ledger} checks.
    function _capFixed(Model memory m, uint256 uncapped) internal pure {
        m.capped = true;
        uint256[2] memory cut;
        uint256[2] memory rank;
        for (uint256 i = 0; i < 2; i++) {
            cut[i] = m.feeAssets[i] * m.accrual / uncapped;
            rank[i] = m.feeAssets[i] * m.accrual % uncapped;
        }
        if (cut[0] + cut[1] < m.accrual) {
            bool firstCut = cut[0] != m.feeAssets[0];
            bool secondCut = cut[1] != m.feeAssets[1];
            if (secondCut && (!firstCut || rank[1] >= rank[0])) cut[1] += 1;
            else cut[0] += 1;
        }
        m.feeAssets[0] = cut[0];
        m.feeAssets[1] = cut[1];
    }

    function _split(Model memory m, uint256 assets, uint256 supply) internal pure {
        if (m.totalFeeAssets == 0 || m.totalFeeAssets >= assets) return;
        m.feeEarnShares = Math.mulDiv(m.totalFeeAssets, supply, assets - m.totalFeeAssets);
        _allocate(m);
    }

    /// @dev Splits the fee EarnShare pro rata to each slot's fee assets, rounded down, with the last nonzero slot
    ///      taking the rest.
    function _allocate(Model memory m) internal pure {
        uint256 last = 3;
        for (uint256 i = 0; i < 3; i++) {
            if (m.feeAssets[i] != 0) last = i;
        }
        uint256 assigned;
        for (uint256 i = 0; i < 3; i++) {
            if (i == last) {
                m.earnShares[i] = m.feeEarnShares - assigned;
            } else if (m.feeAssets[i] != 0) {
                m.earnShares[i] = Math.mulDiv(m.feeEarnShares, m.feeAssets[i], m.totalFeeAssets);
                assigned += m.earnShares[i];
            }
        }
    }

    function _targetAt(uint256 base, uint256 startedAt) internal view returns (uint256) {
        if (base == 0 || block.timestamp <= startedAt) return base;
        return base + base * TARGET_BPS / BPS * (block.timestamp - startedAt) / YEAR;
    }

    // Helpers.

    function _feeState() internal view returns (FeeState memory s) {
        s.pending = fees.feeBaselinesPending();
        s.supply = core.totalEarnShares();
        s.assets = s.supply == 0 ? 0 : core.totalAssets();
        s.mark = fees.highWaterMark();
        s.base = fees.targetBase();
        s.startedAt = fees.targetStartedAt();
        uint64 configId = fees.currentFeeConfigId();
        s.remainders = [fees.feeRemainder(configId, 0), fees.feeRemainder(configId, 1), fees.feeRemainder(configId, 4)];
        for (uint256 i = 0; i < 3; i++) {
            s.claimable[i] = fees.claimableEarnShares(recipients[i]);
        }
        s.totalClaimable = fees.totalClaimableEarnShares();
    }

    function _holdings(address actor) internal returns (Holdings memory h) {
        h.actor = actor;
        h.cash = asset.balanceOf(actor);
        h.shares = earnShare.balanceOf(actor);
        for (uint256 i = 0; i < 3; i++) {
            h.balances[i] = earnShare.balanceOf(actors[i]);
            h.values[i] = _previewRedeem(h.balances[i]);
        }
    }

    /// @dev The vault's assets, its EarnShare supply, and the total claimable.
    function _snapshot() internal view returns (uint256 assets, uint256 supply, uint256 claimable) {
        supply = core.totalEarnShares();
        assets = supply == 0 ? 0 : core.totalAssets();
        claimable = fees.totalClaimableEarnShares();
    }

    /// @dev Whether an exact withdrawal of `assets` can be quoted. A refusal the engine documents skips the action;
    ///      any other revert is recorded.
    function _quotable(uint256 assets) internal returns (bool) {
        try core.previewWithdraw(assets) returns (uint256) {
            return true;
        } catch (bytes memory reason) {
            if (!_engineRefusesQuote(reason)) _record(reason);
        }
    }

    /// @dev The quote for held EarnShare never reverts here, so a revert is recorded and quotes nothing.
    function _previewRedeem(uint256 shares) internal returns (uint256) {
        try core.previewRedeem(shares) returns (uint256 assets) {
            return assets;
        } catch (bytes memory reason) {
            _record(reason);
        }
    }

    function _tryDeposit(address actor, uint256 assets) internal returns (uint256 minted) {
        vm.prank(actor);
        try core.deposit(assets, actor, 1) returns (uint256 earnShares) {
            minted = earnShares;
        } catch (bytes memory reason) {
            _expect(reason, Call.Deposit);
        }
    }

    function _actor(uint256 seed) internal view returns (address) {
        return actors[seed % 3];
    }

    function _expect(bytes memory reason, Call call) internal {
        if (!_allowed(reason, call)) _record(reason);
    }

    function _allowed(bytes memory reason, Call call) internal view returns (bool) {
        bytes4 selector = bytes4(reason);
        return reason.length >= 4
            && (selector == EarnVault.InsufficientOutput.selector
                || selector == EarnVault.ExcessiveConversionLoss.selector
                || selector == EarnVault.ExceedsMaxEarnShares.selector
                || selector == EarnVault.ActiveSupplyWithoutBacking.selector
                || selector == EarnVault.ResidualBacking.selector
                || selector == EarnVault.RewardRateLimitExceeded.selector
                || selector == EarnVault.InsufficientEngineShareSurplus.selector
                || _engineAllows(reason, call));
    }

    function _record(bytes memory reason) internal {
        _fail(string.concat("unexpected revert ", vm.toString(reason)));
    }

    function _fail(string memory reason) internal {
        if (bytes(violation).length == 0) violation = reason;
    }
}
