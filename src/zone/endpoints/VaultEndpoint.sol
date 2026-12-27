// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

import { StdPrecompiles } from "tempo-std/StdPrecompiles.sol";

import { IEarnVault } from "../../interfaces/earn/IEarnVault.sol";
import { IPropAMMPriceOracle, IPropAMMVenue } from "../../interfaces/external/propamm/IPropAMMVenue.sol";
import { ZoneEndpoint } from "./ZoneEndpoint.sol";

/// @dev The vault and optional, strictly one-to-one conversion shared by Earn and share-funded cards.
abstract contract VaultEndpoint is ZoneEndpoint {
    struct Vault {
        IEarnVault target;
        address asset;
        address engine;
    }

    struct Conversion {
        IPropAMMVenue pool;
        bytes32 customerId;
        address oracle;
        uint256 par;
    }

    /// @notice On this endpoint a pool customer's rounding credit belongs to one org on one Portal:
    ///         keccak256(portal, org). Org numbers are local to a Zone, so the Portal is part of the owner.
    ///         The pool keeps credit per taker and customer ID, and the endpoint is the taker, so an ID need not
    ///         be unique across endpoints or routers.
    mapping(address pool => mapping(bytes32 customerId => bytes32 owner)) public customerOwner;

    event CustomerBound(address indexed pool, bytes32 indexed customerId, address indexed portal, uint64 org);

    function _vault(IEarnVault target, address share) internal view returns (Vault memory v) {
        v = Vault(target, target.asset(), target.engine());
        if (
            v.asset == share || !StdPrecompiles.TIP20_FACTORY.isTIP20(v.asset) || v.engine.code.length == 0
                || target.earnShare() != share
        ) revert InvalidRoute();
    }

    function _checkVault(Vault memory v, address share) internal view {
        if (v.target.engine() != v.engine || v.target.asset() != v.asset || v.target.earnShare() != share) {
            revert InvalidRoute();
        }
    }

    function _conversion(address asset, address cash, IPropAMMVenue pool, bytes32 customerId)
        internal
        view
        returns (Conversion memory c)
    {
        if (asset == cash) {
            if (address(pool) != address(0) || customerId != 0) revert InvalidRoute();
        } else {
            // TIP-20 decimals are fixed, so par needs no decimal check.
            if (address(pool) == address(0) || customerId == 0) revert InvalidRoute();
            _direction(pool, asset, cash);
            address oracle = pool.oracle();
            c = Conversion(pool, customerId, oracle, 10 ** uint256(IPropAMMPriceOracle(oracle).decimals()));
        }
    }

    function _bindCustomer(Conversion memory c, address portal, uint64 org) internal {
        if (address(c.pool) == address(0)) return;
        bytes32 owner = keccak256(abi.encode(portal, org));
        bytes32 bound = customerOwner[address(c.pool)][c.customerId];
        if (bound == owner) return;
        if (bound != 0) revert InvalidRoute();
        customerOwner[address(c.pool)][c.customerId] = owner;
        emit CustomerBound(address(c.pool), c.customerId, portal, org);
    }

    function _direction(IPropAMMVenue pool, address from, address to) private view returns (bool) {
        address base = pool.baseToken();
        address quote = pool.quoteToken();
        if (base == from && quote == to) return true;
        if (quote == from && base == to) return false;
        revert InvalidRoute();
    }

    /// @dev The pool enforces freshness and zero tolerance at par. Check both sides, not just its report.
    function _convert(Conversion memory c, address from, address to, uint256 amount, bytes32 ref) internal {
        bool sell = _direction(c.pool, from, to);
        if (c.pool.oracle() != c.oracle) revert InvalidRoute();
        uint256 beforeIn = _balance(from);
        uint256 beforeOut = _balance(to);
        _approve(from, address(c.pool), amount);
        uint256 out =
            c.pool.swapExactInput(sell, amount, amount, address(this), c.customerId, ref, block.timestamp, c.par, 0, 0);
        _spent(from, address(c.pool));
        if (out != amount || _balance(from) != beforeIn - amount || _balance(to) != beforeOut + amount) {
            revert IncorrectAmount();
        }
        if (c.pool.oracle() != c.oracle || _direction(c.pool, from, to) != sell) revert InvalidRoute();
    }
}
