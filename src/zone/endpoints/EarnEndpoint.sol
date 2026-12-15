// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";

import { IEarnVault } from "../../interfaces/earn/IEarnVault.sol";
import { IPropAMMVenue } from "../../interfaces/external/propamm/IPropAMMVenue.sol";
import { Order, Route } from "../../interfaces/zone/IZoneEndpoint.sol";
import { ZoneEndpoint } from "./ZoneEndpoint.sol";
import { VaultEndpoint } from "./VaultEndpoint.sol";

/// @notice One Earn gateway for many Zones, orgs and vaults. Deposit and redemption are independent routes.
contract EarnEndpoint is VaultEndpoint {
    struct Position {
        Vault vault;
        Conversion conversion;
        bool deposit;
    }

    mapping(bytes32 id => Position) private _positions;

    // Preserve the ZoneRouter settlement interface. The Portal's later credit is a separate outcome.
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

    constructor(address operator_) ZoneEndpoint(operator_) { }

    function position(bytes32 id) external view returns (Position memory) {
        return _positions[id];
    }

    /// @param pool Zero iff the private asset is already the vault asset.
    function registerVault(
        Route calldata r,
        IEarnVault target,
        IPropAMMVenue pool,
        bytes32 customerId,
        bool deposit,
        bytes32 version
    ) external onlyOperator returns (bytes32 id) {
        if (r.input == r.output) revert InvalidRoute();
        Vault memory v = _vault(target, deposit ? r.output : r.input);
        address cash = deposit ? r.input : r.output;
        Conversion memory c = _conversion(v.asset, cash, pool, customerId);
        Position memory p = Position(v, c, deposit);
        id = _install(r, cash == v.asset ? address(0) : v.asset, keccak256(abi.encode(p)), version);
        _positions[id] = p;
    }

    function _execute(Route memory r, uint128 amount, Order memory o) internal override returns (uint256 out) {
        Position memory p = _positions[o.id];
        Vault memory v = p.vault;
        address share = p.deposit ? r.output : r.input;
        _checkVault(v, share);
        bool convert = address(p.conversion.pool) != address(0);
        uint256 base = convert ? _balance(v.asset) : 0;
        if (p.deposit) {
            if (amount < o.quote) revert IncorrectAmount();
            if (convert) _convert(p.conversion, r.input, v.asset, amount, o.ref);
            _approve(v.asset, address(v.target), amount);
            out = v.target.deposit(amount, address(this), o.minNet);
            _spent(v.asset, address(v.target));
        } else {
            _approve(share, address(v.target), amount);
            out = v.target.redeem(amount, address(this), Math.max(o.quote, o.minNet));
            _spent(share, address(v.target));
            if (out < o.quote) revert IncorrectAmount();
            if (convert) {
                if (_balance(v.asset) != base + out) revert IncorrectAmount();
                _convert(p.conversion, v.asset, r.output, out, o.ref);
            }
        }
        if (convert && _balance(v.asset) != base) revert IncorrectAmount();
        _checkVault(v, share);
    }

    function _record(Route memory r, uint128 amount, Order memory o, uint256 gross, bytes32 hash) internal override {
        Position storage p = _positions[o.id];
        address vault = address(p.vault.target);
        if (p.deposit) emit EarnDeposit(o.ref, vault, r.input, amount, amount, gross, hash);
        else emit EarnRedeem(o.ref, vault, r.output, amount, gross, gross, hash);
    }
}
