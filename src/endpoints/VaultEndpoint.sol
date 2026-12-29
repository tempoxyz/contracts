// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

import { StdPrecompiles } from "tempo-std/StdPrecompiles.sol";

import { IEarnVault } from "../interfaces/earn/IEarnVault.sol";
import { IPropAMMPriceOracle, IPropAMMVenue } from "../interfaces/external/propamm/IPropAMMVenue.sol";
import { ZoneEndpoint } from "./ZoneEndpoint.sol";

/// @dev The vault and optional, strictly one-to-one conversion shared by Earn and share-funded cards.
///      A route pins the vault and pool, not their replaceable parts: the vault's engine and the pool's oracle
///      are read on each callback, and exact balance checks decide whether it settles.
abstract contract VaultEndpoint is ZoneEndpoint {
    struct Vault {
        IEarnVault target;
        address asset;
    }

    function _vault(IEarnVault target, address share) internal view returns (Vault memory v) {
        v = Vault(target, target.asset());
        if (
            v.asset == share || !StdPrecompiles.TIP20_FACTORY.isTIP20(v.asset) || target.engine().code.length == 0
                || target.earnShare() != share
        ) revert InvalidRoute();
    }

    function _checkVault(Vault memory v, address share) internal view {
        if (v.target.asset() != v.asset || v.target.earnShare() != share) revert InvalidRoute();
    }

    /// @dev Zero pool iff the cash is already the vault asset. Otherwise the pool trades exactly that pair.
    function _checkPool(IPropAMMVenue pool, address asset, address cash) internal view {
        if (asset == cash) {
            if (address(pool) != address(0)) revert InvalidRoute();
        } else {
            if (address(pool) == address(0)) revert InvalidRoute();
            _direction(pool, asset, cash);
        }
    }

    /// @dev The pool's other token, which a converted card route settles in.
    function _counterpart(IPropAMMVenue pool, address asset) internal view returns (address) {
        address base = pool.baseToken();
        address quote = pool.quoteToken();
        if (base == asset) return quote;
        if (quote == asset) return base;
        revert InvalidRoute();
    }

    function _direction(IPropAMMVenue pool, address from, address to) private view returns (bool) {
        address base = pool.baseToken();
        address quote = pool.quoteToken();
        if (base == from && quote == to) return true;
        if (quote == from && base == to) return false;
        revert InvalidRoute();
    }

    /// @dev The pool enforces freshness and zero tolerance at par. Check both sides, not just its report.
    ///      The route ID is the pool customer: every route is one Portal and org, so rounding credit, which a
    ///      fill at par never leaves, cannot pass between orgs.
    function _convert(IPropAMMVenue pool, address from, address to, uint256 amount, bytes32 customer, bytes32 ref)
        internal
    {
        bool sell = _direction(pool, from, to);
        // TIP-20 decimals are fixed, so par needs no decimal check.
        uint256 par = 10 ** uint256(IPropAMMPriceOracle(pool.oracle()).decimals());
        uint256 beforeIn = _balance(from);
        uint256 beforeOut = _balance(to);
        _approve(from, address(pool), amount);
        uint256 out =
            pool.swapExactInput(sell, amount, amount, address(this), customer, ref, block.timestamp, par, 0, 0);
        _spent(from, address(pool));
        if (out != amount || _balance(from) != beforeIn - amount || _balance(to) != beforeOut + amount) {
            revert IncorrectAmount();
        }
    }
}
