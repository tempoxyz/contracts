// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

import { ITIP20 } from "tempo-std/interfaces/ITIP20.sol";
import { IEarnVault } from "../../interfaces/earn/IEarnVault.sol";
import { IPropAMMPriceOracle, IPropAMMVenue } from "../../interfaces/external/propamm/IPropAMMVenue.sol";
import { IActionAdmission } from "../../interfaces/zone/IZoneAction.sol";
import { ZoneAction } from "./ZoneAction.sol";

/// @notice One synchronous Earn direction. Deposit and exit are separate destinations so issuer admission,
///         pool access, delegated calls and deprecation of the entry cannot implicitly authorize or stop the exit.
contract EarnAction is ZoneAction {
    struct Route {
        IEarnVault vault;
        address privateAsset;
        IPropAMMVenue pool;
        bytes32 customerId;
    }

    enum Direction {
        Deposit,
        Redeem
    }

    IEarnVault public immutable vault;
    address public immutable engine;
    address public immutable asset;
    IPropAMMVenue public immutable pool;
    bytes32 public immutable customerId;
    address public immutable oracle;
    uint256 public immutable par;
    bool public immutable baseToQuote;
    Direction public immutable direction;

    error InvalidRoute();

    /// @param payout The vault on deposit (mint), or the actual TIP-20 sender on redemption (venue or engine).
    /// @param gate Mandatory on deposits, forbidden on exits. Neither replaces Zone or token policy.
    constructor(Route memory route, Direction side, address payout, IActionAdmission gate)
        ZoneAction(
            side == Direction.Deposit ? route.privateAsset : route.vault.earnShare(),
            side == Direction.Deposit ? route.vault.earnShare() : route.privateAsset,
            gate,
            address(route.pool) == address(0) ? address(0) : route.vault.asset(),
            _payouts(payout, address(route.pool))
        )
    {
        bool deposit = side == Direction.Deposit;
        if (deposit ? address(gate).code.length == 0 || payout != address(route.vault) : address(gate) != address(0)) {
            revert InvalidRoute();
        }
        direction = side;
        vault = route.vault;
        asset = vault.asset();
        engine = vault.engine();
        if (route.privateAsset == vault.earnShare() || asset == vault.earnShare() || engine.code.length == 0) {
            revert InvalidRoute();
        }

        pool = route.pool;
        customerId = route.customerId;
        if (asset == route.privateAsset) {
            if (address(pool) != address(0) || customerId != 0) revert InvalidRoute();
        } else {
            if (
                address(pool) == address(0) || customerId == 0
                    || ITIP20(asset).decimals() != ITIP20(route.privateAsset).decimals()
            ) revert InvalidRoute();
            address from = deposit ? route.privateAsset : asset;
            address to = deposit ? asset : route.privateAsset;
            baseToQuote = pool.baseToken() == from;
            if (baseToQuote ? pool.quoteToken() != to : pool.baseToken() != to || pool.quoteToken() != from) {
                revert InvalidRoute();
            }
            oracle = pool.oracle();
            par = 10 ** uint256(IPropAMMPriceOracle(oracle).decimals());
        }
    }

    function _payouts(address payout, address pool_) private pure returns (address[] memory sources) {
        sources = new address[](pool_ == address(0) ? 1 : 2);
        sources[0] = payout;
        if (pool_ != address(0)) sources[1] = pool_;
    }

    /// @dev Both directions encode (Terms, uint128 minVaultAssets, uint128 minNetOutput).
    function _execute(uint128 amount, bytes32 ref, bytes calldata args) internal override returns (uint256, uint128) {
        if (args.length != 64) revert InvalidTerms();
        (uint128 minAssets, uint128 minNet) = abi.decode(args, (uint128, uint128));
        if (minNet == 0 || minAssets == 0) revert InvalidTerms();
        _checkRoute();
        bool convert = address(pool) != address(0);
        uint256 baseline = convert ? _balance(asset) : 0;
        uint256 gross;
        if (direction == Direction.Deposit) {
            if (amount < minAssets) revert InvalidTerms();
            if (convert) {
                _swap(inputToken, amount, ref);
                _checkBalance(asset, baseline + amount);
            }
            _approve(asset, address(vault), amount);
            gross = vault.deposit(amount, address(this), minNet);
            _checkSpent(asset, address(vault));
        } else {
            _approve(inputToken, address(vault), amount);
            gross = vault.redeem(amount, address(this), minAssets);
            _checkSpent(inputToken, address(vault));
            if (gross < minAssets) revert InvalidTerms();
            if (convert) {
                _checkBalance(asset, baseline + gross);
                _swap(asset, gross, ref);
            }
        }
        if (convert) _checkBalance(asset, baseline);
        _checkRoute();
        return (gross, minNet);
    }

    function _checkRoute() private view {
        address share = direction == Direction.Deposit ? outputToken : inputToken;
        if (
            vault.engine() != engine || vault.asset() != asset || vault.earnShare() != share
                || (address(pool) != address(0) && pool.oracle() != oracle)
        ) revert InvalidRoute();
    }

    /// @dev DirectPropAMM enforces freshness and exact oracle price. Never credit an off-par or partial fill.
    function _swap(address token, uint256 amount, bytes32 ref) private {
        _approve(token, address(pool), amount);
        uint256 out = pool.swapExactInput(
            baseToQuote, amount, amount, address(this), customerId, ref, block.timestamp, par, 0, 0
        );
        _checkSpent(token, address(pool));
        if (out != amount) revert UnexpectedBalance();
    }
}
