// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

import { IERC20Metadata } from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";

import { IERC20Allowance } from "../interfaces/external/IERC20Allowance.sol";
import { ISpender } from "../interfaces/zone/ISpender.sol";
import { IZonePortalFees } from "../interfaces/zone/IZonePortalFees.sol";
import { IEarnVault } from "../interfaces/earn/IEarnVault.sol";
import { IERC20Like } from "../interfaces/external/IERC20Like.sol";
import { IPropAMMPriceOracle, IPropAMMVenue } from "../interfaces/external/propamm/IPropAMMVenue.sol";
import {
    EncryptedDepositPayload,
    IWithdrawalReceiver,
    IZoneFactory,
    IZonePortal,
    ZONE_FACTORY_ADDRESS,
    ZONE_MESSENGER_ADDRESS,
    ZoneInfo
} from "../interfaces/external/tempo/IZone.sol";

/// @title ZoneRouter
/// @notice Ownerless router for one Zone's withdrawal callbacks: Earn deposits and redemptions, and spends
///         through spenders fixed at deployment.
/// @dev Specified in docs/zone/zone-router.md. Every setting is fixed by the constructor; a different
///      mode is a new router. Ops 0 and 1 keep SingleZoneEarnRouter's callback layout and behavior. Op 2
///      (Spend) transfers exactly the sender's `maxInput` to a listed spender, measures what it used once
///      the spender hands back the rest, and returns the change to the source Zone, so no spender can take
///      more than the sender allowed.
/// @custom:reentrancy-guard locked
/// gStanding records every token and spender given a standing allowance in _approveStanding.
/// @custom:ghost mapping(address => mapping(address => bool)) gStanding
/// @custom:ghost address gTransferToken
/// @custom:ghost address gTransferTo
/// @custom:ghost uint256 gTransferAmount
/// @custom:ghost uint256 gChangeReturned
/// @custom:invariant allowedZoneId != 0 && portal != address(0)
/// @custom:invariant enabledOps != 0 && enabledOps <= ALL_OPS
/// @custom:invariant forall uint256 i :: i < _moreSpenderList.length ==> _moreSpenders[_moreSpenderList[i]]
/// @custom:invariant !_moreSpenders[address(0)]
/// @custom:invariant !_MORE_SPENDERS ==> _moreSpenderList.length == 0
/// @custom:invariant (enabledOps & (OP_DEPOSIT | OP_REDEEM)) == 0 ==> earnVault == address(0) && privateAsset == address(0)
/// @custom:invariant (enabledOps & (OP_DEPOSIT | OP_REDEEM)) == 0 ==> vaultAsset == address(0) && earnShare == address(0)
/// @custom:invariant (enabledOps & (OP_DEPOSIT | OP_REDEEM)) != 0 ==> earnVault != address(0) && privateAsset != address(0)
/// @custom:invariant (enabledOps & (OP_DEPOSIT | OP_REDEEM)) != 0 ==> vaultAsset != address(0) && earnShare != address(0)
/// @custom:invariant privateAsset != earnShare || privateAsset == address(0)
/// @custom:invariant (address(pool) != address(0)) == (privateAsset != vaultAsset)
/// @custom:invariant (address(pool) != address(0)) == (customerId != bytes32(0))
/// @custom:invariant address(pool) == address(0) ==> !privateAssetIsBase
contract ZoneRouter is IWithdrawalReceiver {
    enum Op {
        Deposit,
        Redeem,
        Spend
    }

    uint8 public constant OP_DEPOSIT = 1 << 0;
    uint8 public constant OP_REDEEM = 1 << 1;
    uint8 public constant OP_SPEND = 1 << 2;
    uint8 private constant ALL_OPS = OP_DEPOSIT | OP_REDEEM | OP_SPEND;
    /// @dev Head sizes of CallbackData and SpendData: one word per member, dynamic members as offsets.
    uint256 private constant CALLBACK_DATA_HEAD = 6 * 32;
    uint256 private constant SPEND_DATA_HEAD = 5 * 32;

    /// @notice A router's complete, immutable configuration.
    /// @dev Earn ops require the Earn bindings and forbid them otherwise; Spend requires spenders and
    ///      forbids them otherwise. Spender order is part of the mode and so of its factory address.
    struct Mode {
        uint32 zoneId;
        uint8 enabledOps;
        address earnVault;
        address privateAsset;
        address pool;
        bytes32 customerId;
        address[] spenders;
    }

    /// @notice Ops 0 and 1: encrypted return data without a caller-selected Portal.
    struct ZoneReturn {
        uint256 keyIndex;
        EncryptedDepositPayload encrypted;
        address refundRecipient;
    }

    /// @notice Ops 0 and 1, byte-identical to SingleZoneEarnRouter's callback data.
    struct CallbackData {
        Op op;
        uint128 minVaultAssets;
        uint128 minEarnShares;
        uint128 minOutputAmount;
        bytes32 actionId;
        ZoneReturn zoneReturn;
    }

    /// @notice Op 2's return of unused input, with a cap on the Portal's deposit fee.
    struct SpendReturn {
        uint256 keyIndex;
        EncryptedDepositPayload encrypted;
        address refundRecipient;
        uint128 maxDepositFee;
    }

    /// @notice Op 2: the spender, the most input it may use, its own data, and the change return.
    /// @dev Size `maxInput` so the change is zero or at least the Portal's deposit fee plus bounce-back reserve.
    struct SpendData {
        Op op;
        address spender;
        uint128 maxInput;
        bytes spenderData;
        SpendReturn zoneReturn;
    }

    struct Operation {
        uint128 minVaultAssets;
        uint128 minEarnShares;
        uint128 minOutputAmount;
        bytes32 actionId;
    }

    /// @notice The only accepted source Zone.
    uint32 public immutable allowedZoneId;
    /// @notice That Zone's Portal, read once from the Zone factory: a Zone's Portal never changes.
    address public immutable portal;
    /// @notice Bitmask of OP_DEPOSIT, OP_REDEEM and OP_SPEND.
    uint8 public immutable enabledOps;
    /// @notice The only EarnVault this router uses; zero without Earn ops.
    address public immutable earnVault;
    /// @notice The private stablecoin for Earn ops; zero without Earn ops.
    address public immutable privateAsset;
    /// @notice The EarnVault base asset; zero without Earn ops.
    address public immutable vaultAsset;
    /// @notice The EarnShare; zero without Earn ops.
    address public immutable earnShare;
    /// @notice The DirectPropAMM pool converting the private asset at par; zero when none is needed.
    IPropAMMVenue public immutable pool;
    /// @notice The pool rounding route and trade-memo customer identifier; zero without a pool.
    bytes32 public immutable customerId;
    /// @notice Whether the private asset is the pool's base token; false without a pool.
    bool public immutable privateAssetIsBase;
    /// @dev The pool's par price, read once at construction; zero without a pool. DirectPropAMM keeps its
    ///      oracle's decimals fixed (a replacement oracle with other decimals reverts), and a stale price could
    ///      only make the zero-tolerance swap revert, never convert off par.
    uint256 private immutable _parPrice;

    /// @dev How many spenders are held in immutables.
    uint256 private constant _INLINE_SPENDERS = 4;

    // The first four spenders are immutables, so a Spend and its spender's router check read no storage;
    // spenders past the fourth, which modes rarely need, are kept in storage read only when there are more.
    address private immutable _SPENDER_0;
    address private immutable _SPENDER_1;
    address private immutable _SPENDER_2;
    address private immutable _SPENDER_3;
    bool private immutable _MORE_SPENDERS;

    /// @dev Spenders past the fourth, written once by the constructor.
    mapping(address spender => bool listed) private _moreSpenders;
    /// @dev Spenders past the fourth, in deployment order.
    address[] private _moreSpenderList;

    bool private transient locked;

    event EarnDeposit(
        bytes32 indexed actionId,
        address indexed earnVault,
        address indexed inputToken,
        uint256 inputAmount,
        uint256 vaultAssets,
        uint256 earnShares,
        bytes32 zoneDepositHash
    );
    event EarnRedeem(
        bytes32 indexed actionId,
        address indexed earnVault,
        address indexed outputToken,
        uint256 earnShares,
        uint256 vaultAssets,
        uint256 outputAmount,
        bytes32 zoneDepositHash
    );
    /// @notice A Spend settled. Carries no senderTag, action ID or Zone account.
    /// @dev Not proof of a Zone spend by itself: bind it to the source Portal's `WithdrawalProcessed` for this
    ///      router in the same transaction.
    event Spent(address indexed spender, address indexed token, uint256 used, uint256 change, bytes32 zoneDepositHash);

    error AmountOverflow();
    error BadFlow();
    error DepositFeeTooHigh(uint128 fee);
    error InsufficientOutput();
    error InvalidCustomerId();
    error InvalidEarnBinding();
    error InvalidEarnVault();
    error InvalidMaxInput();
    error InvalidOps();
    error InvalidPool();
    error InvalidPrivateAsset();
    error InvalidRoutePair();
    error InvalidSpend();
    error InvalidSpenders();
    error InvalidSourcePortal();
    error NotZoneMessenger();
    error OpDisabled();
    error ReentrantCall();
    error ResidualBalance();
    error TokenCallFailed();
    error TokenCallFalse();
    error UnknownSpender();
    error WrongInputToken();
    error WrongSourceZone();
    error ZeroAddress();
    error ZeroAmount();

    modifier nonReentrant() {
        if (locked) revert ReentrantCall();
        locked = true;
        _;
        locked = false;
    }

    /// @custom:ensures allowedZoneId == mode.zoneId && enabledOps == mode.enabledOps
    /// @custom:ensures earnVault == mode.earnVault && privateAsset == mode.privateAsset
    /// @custom:ensures address(pool) == mode.pool && customerId == mode.customerId
    /// @custom:ensures forall uint256 i :: i < _moreSpenderList.length ==> _moreSpenderList[i] == mode.spenders[i + 4]
    /// @custom:ensures forall uint256 i, uint256 j :: i < j && j < mode.spenders.length ==> mode.spenders[i] != mode.spenders[j]
    constructor(Mode memory mode) {
        if (mode.zoneId == 0) revert WrongSourceZone();
        address portal_ = IZoneFactory(ZONE_FACTORY_ADDRESS).zones(mode.zoneId).portal;
        if (portal_ == address(0) || !IZoneFactory(ZONE_FACTORY_ADDRESS).isZonePortal(portal_)) {
            revert InvalidSourcePortal();
        }
        if (mode.enabledOps == 0 || mode.enabledOps & ~ALL_OPS != 0) revert InvalidOps();

        address vaultAsset_;
        address earnShare_;
        bool privateIsBase;
        uint256 parPrice_;
        if (mode.enabledOps & (OP_DEPOSIT | OP_REDEEM) != 0) {
            (vaultAsset_, earnShare_, privateIsBase, parPrice_) =
                _validateEarn(mode.earnVault, mode.privateAsset, mode.pool, mode.customerId);
        } else if (
            mode.earnVault != address(0) || mode.privateAsset != address(0) || mode.pool != address(0)
                || mode.customerId != bytes32(0)
        ) {
            revert InvalidEarnBinding();
        }
        earnVault = mode.earnVault;
        privateAsset = mode.privateAsset;
        vaultAsset = vaultAsset_;
        earnShare = earnShare_;
        pool = IPropAMMVenue(mode.pool);
        customerId = mode.customerId;
        privateAssetIsBase = privateIsBase;
        _parPrice = parPrice_;

        bool spends = mode.enabledOps & OP_SPEND != 0;
        if (spends != (mode.spenders.length != 0)) revert InvalidSpenders();
        /// @custom:invariant i <= mode.spenders.length
        /// @custom:invariant _moreSpenderList.length == (i > _INLINE_SPENDERS ? i - _INLINE_SPENDERS : 0)
        /// @custom:invariant !_moreSpenders[address(0)]
        /// @custom:invariant forall uint256 j :: j < _moreSpenderList.length ==> _moreSpenderList[j] == mode.spenders[j + 4] && _moreSpenders[_moreSpenderList[j]]
        /// @custom:invariant forall uint256 j, uint256 k :: j < k && k < i ==> mode.spenders[j] != mode.spenders[k]
        for (uint256 i = 0; i < mode.spenders.length; i++) {
            address spender = mode.spenders[i];
            if (spender == address(0) || spender.code.length == 0) revert InvalidSpenders();
            /// @custom:invariant j <= i
            /// @custom:invariant forall uint256 m :: m < j ==> mode.spenders[m] != spender
            for (uint256 j = 0; j < i; j++) {
                if (mode.spenders[j] == spender) revert InvalidSpenders();
            }
            if (i >= _INLINE_SPENDERS) {
                _moreSpenders[spender] = true;
                _moreSpenderList.push(spender);
            }
        }
        _SPENDER_0 = _spenderAt(mode.spenders, 0);
        _SPENDER_1 = _spenderAt(mode.spenders, 1);
        _SPENDER_2 = _spenderAt(mode.spenders, 2);
        _SPENDER_3 = _spenderAt(mode.spenders, 3);
        _MORE_SPENDERS = mode.spenders.length > _INLINE_SPENDERS;

        allowedZoneId = mode.zoneId;
        portal = portal_;
        enabledOps = mode.enabledOps;

        // Every Earn op's spenders are immutable, so their standing maximum approvals are set once here and
        // ops never read an allowance: a TIP-20 never spends down a maximum allowance (TIP-1000 charges each
        // new allowance slot, so this moves that cost from the first op to deployment).
        if (mode.enabledOps & OP_DEPOSIT != 0) {
            _approveStanding(vaultAsset_, mode.earnVault);
            _approveMax(earnShare_, portal_);
            if (mode.pool != address(0)) _approveStanding(mode.privateAsset, mode.pool);
        }
        if (mode.enabledOps & OP_REDEEM != 0) {
            _approveStanding(earnShare_, mode.earnVault);
            _approveMax(mode.privateAsset, portal_);
            if (mode.pool != address(0)) _approveStanding(vaultAsset_, mode.pool);
        }
    }

    /// @notice The spenders Spend may use, in deployment order.
    function spenders() external view returns (address[] memory list) {
        uint256 inlineCount = _SPENDER_0 == address(0)
            ? 0
            : _SPENDER_1 == address(0) ? 1 : _SPENDER_2 == address(0) ? 2 : _SPENDER_3 == address(0) ? 3 : 4;
        list = new address[](inlineCount + _moreSpenderList.length);
        if (inlineCount > 0) list[0] = _SPENDER_0;
        if (inlineCount > 1) list[1] = _SPENDER_1;
        if (inlineCount > 2) list[2] = _SPENDER_2;
        if (inlineCount > 3) list[3] = _SPENDER_3;
        for (uint256 i = 0; i < _moreSpenderList.length; i++) {
            list[inlineCount + i] = _moreSpenderList[i];
        }
    }

    /// @notice Whether Spend may use `spender`, fixed at deployment.
    function isSpender(address spender) public view returns (bool) {
        return spender != address(0)
            && (spender == _SPENDER_0
                || spender == _SPENDER_1
                || spender == _SPENDER_2
                || spender == _SPENDER_3
                || (_MORE_SPENDERS && _moreSpenders[spender]));
    }

    /// @notice Sets the router's standing approval of `token` to its Zone's Portal, which a spend's
    ///         first callback would otherwise set. Permissionless: the router holds no balance between
    ///         callbacks beyond a residue, and the Portal is the Zone's own.
    /// @dev Invariant: the Portal moves the router's tokens only inside a `depositEncrypted` call the router makes.
    function warm(address token) external {
        _approvePortal(token, portal, type(uint256).max);
    }

    /// @custom:ensures flow == uint8(Op.Deposit) ==> result == ((enabledOps & OP_DEPOSIT) != 0)
    /// @custom:ensures flow == uint8(Op.Redeem) ==> result == ((enabledOps & OP_REDEEM) != 0)
    /// @custom:ensures flow == uint8(Op.Spend) ==> result == ((enabledOps & OP_SPEND) != 0)
    /// @custom:ensures flow > uint8(Op.Spend) ==> !result
    function supportsFlow(uint8 flow) external view returns (bool) {
        return flow <= uint8(Op.Spend) && enabledOps & (1 << flow) != 0;
    }

    /// @notice The oracle price at which one private-asset unit converts to exactly one vault-asset unit.
    /// @dev Zero for a router without a pool, which has no conversion price.
    /// @custom:ensures address(pool) == address(0) ==> result == 0
    function parPrice() public view returns (uint256) {
        if (!_converts()) return 0;
        return _parPrice;
    }

    /// @notice Pool state and output inventory for each Earn op, as SingleZoneEarnRouter reports it.
    /// @dev Not a guaranteed executable conversion: execution also depends on the pool's oracle freshness
    ///      and deviation guard and on token policy. A router without a pool, including one without Earn
    ///      ops, reports an unpaused, admitted, at-par route with unlimited liquidity.
    /// @custom:ensures address(pool) == address(0) ==> !paused && admitted && atPar
    /// @custom:ensures address(pool) == address(0) ==> depositLiquidity == type(uint256).max
    /// @custom:ensures address(pool) == address(0) ==> redeemLiquidity == type(uint256).max
    function liquidityStatus()
        external
        view
        returns (bool paused, bool admitted, bool atPar, uint256 depositLiquidity, uint256 redeemLiquidity)
    {
        if (!_converts()) return (false, true, true, type(uint256).max, type(uint256).max);
        paused = pool.paused();
        admitted = pool.takerAllowed(address(this)) && pool.recipientAllowed(address(this))
            && pool.resolveRecipient(address(this)) == address(this);
        try IPropAMMPriceOracle(pool.oracle()).latestPrice() returns (uint256 price, uint256) {
            atPar = price == parPrice();
        } catch { }
        depositLiquidity = IERC20Like(vaultAsset).balanceOf(address(pool));
        redeemLiquidity = IERC20Like(privateAsset).balanceOf(address(pool));
    }

    /// Standing approvals (outside the Portal's) go only to the EarnVault, for the vault asset or EarnShare, or to the pool, for a route token.
    /// @custom:ensures forall address t, address s :: gStanding[t][s] && !old(gStanding[t][s]) ==> (s == earnVault && (t == vaultAsset || t == earnShare)) || (s == address(pool) && address(pool) != address(0) && (t == privateAsset || t == vaultAsset))
    /// @custom:ensures msg.sender == ZONE_MESSENGER_ADDRESS
    /// @custom:ensures sourceZoneId == allowedZoneId && sourcePortal == portal && amount > 0
    /// @custom:ensures result == IWithdrawalReceiver.onWithdrawalReceived.selector
    /// @custom:ensures forall address a :: _moreSpenders[a] == old(_moreSpenders[a])
    /// @custom:ensures _moreSpenderList.length == old(_moreSpenderList.length)
    /// @custom:ensures !locked
    function onWithdrawalReceived(
        uint32 sourceZoneId,
        address sourcePortal,
        bytes32,
        address token,
        uint128 amount,
        bytes calldata callbackData
    ) external override nonReentrant returns (bytes4) {
        if (sourceZoneId != allowedZoneId) revert WrongSourceZone();
        _validateWithdrawal(sourceZoneId, sourcePortal, amount);
        uint256 inputBalanceBefore = IERC20Like(token).balanceOf(address(this)) - amount;

        uint256 rawOp = _decodeRawOp(callbackData);
        if (rawOp > uint256(Op.Spend)) revert BadFlow();
        if (enabledOps & (1 << rawOp) == 0) revert OpDisabled();
        /// @custom:assert rawOp != uint256(Op.Deposit) || (enabledOps & OP_DEPOSIT) != 0
        /// @custom:assert rawOp != uint256(Op.Redeem) || (enabledOps & OP_REDEEM) != 0
        /// @custom:assert rawOp == uint256(Op.Deposit) || rawOp == uint256(Op.Redeem) || (enabledOps & OP_SPEND) != 0

        if (Op(rawOp) == Op.Spend) {
            // An exact spend already measured the balance back at inputBalanceBefore, and nothing moved since.
            if (!_handleSpend(sourcePortal, token, amount, inputBalanceBefore + amount, _spendData(callbackData))) {
                return IWithdrawalReceiver.onWithdrawalReceived.selector;
            }
        } else {
            CallbackData calldata data = _callbackData(callbackData);
            Operation memory operation = Operation({
                minVaultAssets: data.minVaultAssets,
                minEarnShares: data.minEarnShares,
                minOutputAmount: data.minOutputAmount,
                actionId: data.actionId
            });
            if (Op(rawOp) == Op.Deposit) {
                if (token != privateAsset) revert WrongInputToken();
                /// @custom:assert rawOp == uint256(Op.Deposit) && token == privateAsset
                _handleDeposit(sourcePortal, token, amount, data.zoneReturn, operation);
            } else {
                if (token != earnShare) revert WrongInputToken();
                /// @custom:assert rawOp == uint256(Op.Redeem) && token == earnShare
                _handleRedeem(sourcePortal, amount, data.zoneReturn, operation);
            }
        }

        _requireBalance(token, inputBalanceBefore);
        return IWithdrawalReceiver.onWithdrawalReceived.selector;
    }

    /// @param balanceBefore The router's `token` balance on entry, input included: only static calls run before the transfer.
    function _handleSpend(
        address sourcePortal,
        address token,
        uint128 amount,
        uint256 balanceBefore,
        SpendData calldata data
    ) private returns (bool returnedChange) {
        if (!isSpender(data.spender)) revert UnknownSpender();
        if (data.maxInput == 0 || data.maxInput > amount) revert InvalidMaxInput();
        if (data.zoneReturn.refundRecipient == address(0)) revert ZeroAddress();
        /// @custom:assert isSpender(data.spender) && data.zoneReturn.refundRecipient != address(0)
        /// @custom:assert 0 < data.maxInput && data.maxInput <= amount

        // A transfer instead of an approval: the spender holds no allowance from the router, so it can
        // never take more than maxInput, and no router -> spender allowance slot is written.
        _safeTransfer(token, data.spender, data.maxInput);
        /// @custom:assert gTransferToken == token && gTransferTo == data.spender && gTransferAmount == data.maxInput
        ISpender(data.spender).spendFrom(token, data.maxInput, data.spenderData);
        uint256 balanceAfter = IERC20Like(token).balanceOf(address(this));

        // A spender that used nothing, or handed back more than it was sent, must not look settled.
        if (balanceAfter >= balanceBefore) revert InvalidSpend();
        uint256 used = balanceBefore - balanceAfter;
        if (used > data.maxInput) revert InvalidSpend();

        /// @custom:assert balanceAfter < balanceBefore && used == balanceBefore - balanceAfter
        /// @custom:assert 0 < used && used <= data.maxInput
        uint256 change = amount - used;
        bytes32 zoneDepositHash;
        if (change != 0) {
            /// @custom:ghost gChangeReturned = change
            // The fee is read once the spender has run, since the Portal's fee may change while it runs. The
            // Portal enforces everything else about the return itself: its depositEncrypted reverts while it is
            // paused, for a token it has not enabled or whose deposits are inactive, and for change below its
            // deposit fee plus bounce-back reserve (DepositTooSmall), and any of these rolls back the spend.
            uint128 fee = _checkDepositFee(sourcePortal, data.zoneReturn.maxDepositFee);
            /// @custom:assert fee <= data.zoneReturn.maxDepositFee
            /// @custom:assert sourcePortal == portal && change == amount - used
            _approvePortal(token, sourcePortal, change);
            zoneDepositHash = IZonePortal(sourcePortal)
                .depositEncrypted(
                    token,
                    _toUint128(change),
                    data.zoneReturn.keyIndex,
                    data.zoneReturn.encrypted,
                    data.zoneReturn.refundRecipient
                );
        }
        /// @custom:assert change == 0 || gChangeReturned == change
        emit Spent(data.spender, token, used, change, zoneDepositHash);
        returnedChange = change != 0;
    }

    /// @dev Requires the Portal's deposit fee to be within the sender's cap, which the Portal does not enforce.
    /// @custom:ensures fee <= maxDepositFee
    function _checkDepositFee(address sourcePortal, uint128 maxDepositFee) private view returns (uint128 fee) {
        fee = IZonePortalFees(sourcePortal).calculateDepositFee();
        if (fee > maxDepositFee) revert DepositFeeTooHigh(fee);
    }

    function _handleDeposit(
        address sourcePortal,
        address token,
        uint128 amount,
        ZoneReturn calldata zoneReturn,
        Operation memory operation
    ) private {
        _validateSourceReturn(zoneReturn);
        uint256 earnShareBalanceBefore = IERC20Like(earnShare).balanceOf(address(this));
        uint256 vaultAssets = _converts()
            ? _swap(
                privateAsset,
                vaultAsset,
                amount,
                operation.minVaultAssets,
                operation.actionId,
                IERC20Like(vaultAsset).balanceOf(address(this))
            )
            : amount;
        if (vaultAssets == 0 || vaultAssets < operation.minVaultAssets) revert InsufficientOutput();
        /// @custom:assert vaultAssets == amount && vaultAssets >= operation.minVaultAssets

        uint256 earnShares = IEarnVault(earnVault).deposit(vaultAssets, address(this), operation.minEarnShares);
        if (earnShares == 0 || earnShares < operation.minEarnShares) revert InsufficientOutput();
        /// @custom:assert earnShares > 0 && earnShares >= operation.minEarnShares
        /// @custom:assert sourcePortal == portal && zoneReturn.refundRecipient != address(0)

        bytes32 zoneDepositHash = _depositEncrypted(sourcePortal, earnShare, _toUint128(earnShares), zoneReturn);
        _requireBalance(earnShare, earnShareBalanceBefore);
        emit EarnDeposit(operation.actionId, earnVault, token, amount, vaultAssets, earnShares, zoneDepositHash);
    }

    function _handleRedeem(
        address sourcePortal,
        uint128 amount,
        ZoneReturn calldata zoneReturn,
        Operation memory operation
    ) private {
        _validateSourceReturn(zoneReturn);
        uint256 outputBalanceBefore = IERC20Like(privateAsset).balanceOf(address(this));

        uint256 vaultAssets = IEarnVault(earnVault).redeem(amount, address(this), operation.minVaultAssets);
        if (vaultAssets == 0 || vaultAssets < operation.minVaultAssets) revert InsufficientOutput();
        /// @custom:assert vaultAssets > 0 && vaultAssets >= operation.minVaultAssets

        uint256 outputAmount = _converts()
            ? _swap(
                vaultAsset,
                privateAsset,
                vaultAssets,
                operation.minOutputAmount,
                operation.actionId,
                outputBalanceBefore
            )
            : vaultAssets;
        if (outputAmount == 0 || outputAmount < operation.minOutputAmount) revert InsufficientOutput();
        /// @custom:assert outputAmount == vaultAssets && outputAmount >= operation.minOutputAmount
        /// @custom:assert sourcePortal == portal && zoneReturn.refundRecipient != address(0)

        bytes32 zoneDepositHash = _depositEncrypted(sourcePortal, privateAsset, _toUint128(outputAmount), zoneReturn);
        _requireBalance(privateAsset, outputBalanceBefore);
        emit EarnRedeem(operation.actionId, earnVault, privateAsset, amount, vaultAssets, outputAmount, zoneDepositHash);
    }

    /// @param outputBalanceBefore The router's `tokenOut` balance before the swap, read by the caller.
    function _swap(
        address tokenIn,
        address tokenOut,
        uint256 amountIn,
        uint256 minAmountOut,
        bytes32 actionId,
        uint256 outputBalanceBefore
    ) private returns (uint256 amountOut) {
        _requireRoutePair(tokenIn, tokenOut);
        if (minAmountOut > amountIn) revert InsufficientOutput();

        // A deposit's private-asset input is checked once its whole callback settles, in onWithdrawalReceived,
        // so only a redemption's vault-asset input is checked here.
        bool checksInput = tokenIn == vaultAsset;
        uint256 inputBalanceBefore;
        if (checksInput) inputBalanceBefore = IERC20Like(tokenIn).balanceOf(address(this)) - amountIn;
        bool baseToQuote = (tokenIn == privateAsset) == privateAssetIsBase;
        /// @custom:assert tokenIn == privateAsset && tokenOut == vaultAsset || tokenIn == vaultAsset && tokenOut == privateAsset
        /// @custom:assert minAmountOut <= amountIn && address(pool) != address(0)
        /// @custom:assert baseToQuote == (tokenIn == privateAsset ? privateAssetIsBase : !privateAssetIsBase)

        // Zero tolerance at par rejects any off-par oracle price. The pool still enforces its own
        // freshness and deviation guards.
        // The measured output delta below is authoritative, not the pool's reported amount.
        pool.swapExactInput(
            baseToQuote, amountIn, amountIn, address(this), customerId, actionId, block.timestamp, _parPrice, 0, 0
        );

        uint256 outputBalanceAfter = IERC20Like(tokenOut).balanceOf(address(this));
        if (outputBalanceAfter <= outputBalanceBefore) revert InsufficientOutput();
        amountOut = outputBalanceAfter - outputBalanceBefore;
        if (amountOut != amountIn) revert InsufficientOutput();
        /// @custom:assert amountOut == amountIn && amountOut == outputBalanceAfter - outputBalanceBefore
        if (checksInput) _requireBalance(tokenIn, inputBalanceBefore);
    }

    function _validateEarn(address earnVault_, address privateAsset_, address pool_, bytes32 customerId_)
        private
        view
        returns (address vaultAsset_, address earnShare_, bool privateIsBase, uint256 parPrice_)
    {
        if (earnVault_ == address(0) || earnVault_.code.length == 0) revert InvalidEarnVault();
        vaultAsset_ = IEarnVault(earnVault_).asset();
        earnShare_ = IEarnVault(earnVault_).earnShare();
        if (vaultAsset_ == address(0) || earnShare_ == address(0)) revert InvalidEarnVault();
        if (privateAsset_ == address(0) || privateAsset_ == earnShare_) revert InvalidPrivateAsset();

        if (privateAsset_ == vaultAsset_) {
            if (pool_ != address(0) || customerId_ != bytes32(0)) revert InvalidPrivateAsset();
        } else {
            if (pool_ == address(0) || pool_.code.length == 0) revert InvalidPool();
            if (customerId_ == bytes32(0)) revert InvalidCustomerId();
            IPropAMMVenue venue = IPropAMMVenue(pool_);
            address base = venue.baseToken();
            address quote = venue.quoteToken();
            privateIsBase = base == privateAsset_ && quote == vaultAsset_;
            if (!privateIsBase && !(base == vaultAsset_ && quote == privateAsset_)) revert InvalidRoutePair();
            /// @custom:assert privateIsBase == (base == privateAsset_ && quote == vaultAsset_)
            /// @custom:assert !privateIsBase ==> base == vaultAsset_ && quote == privateAsset_
            // Equal units make the pool's par price an exact 1:1 conversion with no rounding remainder.
            if (IERC20Metadata(privateAsset_).decimals() != IERC20Metadata(vaultAsset_).decimals()) {
                revert InvalidRoutePair();
            }
            parPrice_ = 10 ** uint256(IPropAMMPriceOracle(venue.oracle()).decimals());
        }
    }

    function _validateWithdrawal(uint32 sourceZoneId, address sourcePortal, uint128 amount) private view {
        if (msg.sender != ZONE_MESSENGER_ADDRESS) revert NotZoneMessenger();
        // The messenger relays only from the Zone's registered Portal, which the constructor read once.
        if (sourcePortal != portal) revert InvalidSourcePortal();
        if (amount == 0) revert ZeroAmount();
        /// @custom:assert msg.sender == ZONE_MESSENGER_ADDRESS && sourcePortal == portal && amount != 0
    }

    /// @dev The Portal's depositEncrypted itself rejects a return token it has not enabled, whose deposits
    ///      are inactive, or while it is paused, and every such revert rolls back the whole callback.
    function _validateSourceReturn(ZoneReturn calldata zoneReturn) private pure {
        if (zoneReturn.refundRecipient == address(0)) revert ZeroAddress();
    }

    function _depositEncrypted(address sourcePortal, address token, uint128 amount, ZoneReturn calldata zoneReturn)
        private
        returns (bytes32 hash)
    {
        // The constructor set the standing Portal approval for both Earn ops' return tokens.
        hash = IZonePortal(sourcePortal)
            .depositEncrypted(token, amount, zoneReturn.keyIndex, zoneReturn.encrypted, zoneReturn.refundRecipient);
    }

    /// @dev Ops 0 and 1's tuple, read in place at the offset _decodeRawOp checked. Its head must fit the
    ///      callback data, as abi.decode requires; member reads check their own offsets and values.
    /// Not proved: solar-verify does not model assigning a calldata struct pointer, so callers see an
    /// arbitrary tuple, as they did from abi.decode.
    /// @custom:trusted
    function _callbackData(bytes calldata callbackData) private pure returns (CallbackData calldata data) {
        uint256 tuple = _tupleStart(callbackData, CALLBACK_DATA_HEAD);
        assembly {
            data := tuple
        }
    }

    /// @dev Op 2's tuple, read in place like _callbackData. Not proved, for the same reason.
    /// @custom:trusted
    function _spendData(bytes calldata callbackData) private pure returns (SpendData calldata data) {
        uint256 tuple = _tupleStart(callbackData, SPEND_DATA_HEAD);
        assembly {
            data := tuple
        }
    }

    /// @dev The calldata position of the callback's tuple, once its head of headSize bytes fits.
    function _tupleStart(bytes calldata callbackData, uint256 headSize) private pure returns (uint256 tuple) {
        // Member reads bound offsets only by the end of msg.data. The callback data is the last argument, so it
        // ends msg.data exactly when its length is whole words, as abi.encode output is; requiring that keeps
        // every read from running past the callback data. Unlike abi.decode, a member offset may point back
        // before the tuple, even before the callback data; the sender encodes every member either way.
        uint256 start;
        assembly {
            start := callbackData.offset
        }
        if (start + callbackData.length != msg.data.length) revert BadFlow();
        uint256 tupleOffset = abi.decode(callbackData, (uint256));
        if (tupleOffset > callbackData.length || callbackData.length - tupleOffset < headSize) revert BadFlow();
        tuple = start + tupleOffset;
    }

    /// @custom:ensures callbackData.length >= 32
    /// @custom:ensures abi.decode(callbackData, (uint256)) + 32 <= callbackData.length
    /// @custom:succeeds-if callbackData.length >= 32 && abi.decode(callbackData, (uint256)) + 32 <= callbackData.length
    function _decodeRawOp(bytes calldata callbackData) private pure returns (uint256 rawOp) {
        if (callbackData.length < 32) revert BadFlow();
        uint256 tupleOffset = abi.decode(callbackData, (uint256));
        if (tupleOffset > callbackData.length || callbackData.length - tupleOffset < 32) revert BadFlow();
        assembly {
            rawOp := calldataload(add(callbackData.offset, tupleOffset))
        }
    }

    function _converts() private view returns (bool) {
        return address(pool) != address(0);
    }

    /// @custom:ensures tokenIn == privateAsset && tokenOut == vaultAsset || tokenIn == vaultAsset && tokenOut == privateAsset
    /// @custom:succeeds-if tokenIn == privateAsset && tokenOut == vaultAsset || tokenIn == vaultAsset && tokenOut == privateAsset
    function _requireRoutePair(address tokenIn, address tokenOut) private view {
        if (tokenIn == privateAsset && tokenOut == vaultAsset) return;
        if (tokenIn == vaultAsset && tokenOut == privateAsset) return;
        revert InvalidRoutePair();
    }

    /// @dev `list`'s entry at `i`, or zero past its end.
    function _spenderAt(address[] memory list, uint256 i) private pure returns (address) {
        return i < list.length ? list[i] : address(0);
    }

    function _requireBalance(address token, uint256 expected) private view {
        if (IERC20Like(token).balanceOf(address(this)) != expected) revert ResidualBalance();
    }

    /// @custom:ensures value <= type(uint128).max && result == value
    /// @custom:succeeds-if value <= type(uint128).max
    function _toUint128(uint256 value) private pure returns (uint128) {
        if (value > type(uint128).max) revert AmountOverflow();
        // The explicit bound above makes this narrowing conversion lossless.
        // forge-lint: disable-next-line(unsafe-typecast)
        return uint128(value);
    }

    /// @dev Leaves a standing maximum approval to the Portal, topped up only when it falls below `amount`.
    ///      Clearing it after each deposit would create its allowance slot again on every callback, which
    ///      Tempo charges as a new storage slot (TIP-1000) against the callback's gas limit. Safe only under the
    ///      invariant that the Portal moves the router's tokens only inside a `depositEncrypted` call the router makes.
    function _approvePortal(address token, address portal, uint256 amount) private {
        if (IERC20Allowance(token).allowance(address(this), portal) < amount) {
            _callOptionalReturn(token, abi.encodeCall(IERC20Like.approve, (portal, type(uint256).max)));
        }
    }

    /// @dev A standing maximum allowance for an immutable spender (the EarnVault or pool), set by the constructor:
    ///      every operation returns this router's touched balances to their baseline, so none is left to pull.
    function _approveStanding(address token, address spender) private {
        /// @custom:ghost gStanding[token][spender] = true
        _approveMax(token, spender);
    }

    function _approveMax(address token, address spender) private {
        _callOptionalReturn(token, abi.encodeCall(IERC20Like.approve, (spender, type(uint256).max)));
    }

    function _safeTransfer(address token, address to, uint256 value) private {
        /// @custom:ghost gTransferToken = token
        /// @custom:ghost gTransferTo = to
        /// @custom:ghost gTransferAmount = value
        _callOptionalReturn(token, abi.encodeCall(IERC20Like.transfer, (to, value)));
    }

    function _callOptionalReturn(address token, bytes memory data) private {
        (bool ok, bytes memory returnData) = token.call(data);
        if (!ok) revert TokenCallFailed();
        if (returnData.length != 0 && !abi.decode(returnData, (bool))) revert TokenCallFalse();
    }
}
