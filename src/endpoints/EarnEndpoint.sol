// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

import { ERC165Checker } from "@openzeppelin/contracts/utils/introspection/ERC165Checker.sol";

import { IEarnEngineRedeem } from "../interfaces/earn/engines/IEarnEngineRedeem.sol";
import { IEarnVault } from "../interfaces/earn/IEarnVault.sol";
import { IPropAMMVenue } from "../interfaces/external/propamm/IPropAMMVenue.sol";
import { EarnTerms, IZoneEndpoint, Instruction, Route } from "../interfaces/endpoints/IZoneEndpoint.sol";
import { ZoneEndpoint } from "./ZoneEndpoint.sol";
import { VaultEndpoint } from "./VaultEndpoint.sol";

/// @notice One Earn gateway for many Zones, orgs and vaults. Deposit and redemption are independent routes.
contract EarnEndpoint is VaultEndpoint {
    struct Position {
        Vault vault;
        IPropAMMVenue pool;
        bool deposit;
    }

    mapping(bytes32 id => Position) private _positions;

    // Preserve the ZoneRouter settlement interface. actionId is the reference, unique only within a
    // route; join on Settled for the route ID. The Portal's later credit is a separate outcome.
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

    /// @notice What the terms resolve to: the vault's asset and the direction.
    function position(bytes32 id) external view returns (Position memory) {
        return _positions[id];
    }

    /// @inheritdoc IZoneEndpoint
    function terms(bytes32 id) external view returns (bytes memory) {
        Position storage p = _positions[id];
        return abi.encode(EarnTerms(address(p.vault.target), address(p.pool)));
    }

    /// @dev A route whose output is the vault's share deposits; one whose input is the share redeems.
    function _configure(bytes32 id, Route calldata r, bytes calldata encoded) internal override {
        if (encoded.length != 64 || r.input == r.output) revert InvalidRoute();
        EarnTerms memory t = abi.decode(encoded, (EarnTerms));
        IEarnVault target = IEarnVault(t.vault);
        IPropAMMVenue pool = IPropAMMVenue(t.pool);
        bool deposit = r.output == target.earnShare();
        Vault memory v = _vault(target, deposit ? r.output : r.input);
        // Not every engine redeems at once. A later engine that cannot makes the vault revert, and the input
        // bounces; this only refuses a route that could never settle.
        if (!deposit && !ERC165Checker.supportsInterface(target.engine(), type(IEarnEngineRedeem).interfaceId)) {
            revert InvalidRoute();
        }
        _checkPool(pool, v.asset, deposit ? r.input : r.output);
        _positions[id] = Position(v, pool, deposit);
    }

    function _clear(bytes32 id) internal override {
        delete _positions[id];
    }

    function _execute(Route memory r, uint128 amount, Instruction memory i) internal override returns (uint256 out) {
        if (i.payment != 0) revert InvalidInstruction();
        Position memory p = _positions[i.route];
        Vault memory v = p.vault;
        address share = p.deposit ? r.output : r.input;
        bool convert = address(p.pool) != address(0);
        uint256 base = convert ? _balance(v.asset) : 0;
        if (p.deposit) {
            if (convert) _convert(p.pool, r.input, v.asset, amount, i.route, i.ref);
            // After the pool's code has run, right before the vault is called.
            _checkVault(v, share);
            _approve(v.asset, address(v.target), amount);
            out = v.target.deposit(amount, address(this), i.minNet);
            _spent(v.asset, address(v.target));
        } else {
            _checkVault(v, share);
            // The settlement check enforces minNet plus the fee. Conversion is at par, so this is a floor.
            _approve(share, address(v.target), amount);
            out = v.target.redeem(amount, address(this), i.minNet);
            _spent(share, address(v.target));
            if (convert) {
                if (_balance(v.asset) != base + out) revert IncorrectAmount();
                _convert(p.pool, v.asset, r.output, out, i.route, i.ref);
            }
        }
        if (convert && _balance(v.asset) != base) revert IncorrectAmount();
    }

    function _record(Route memory r, uint128 amount, Instruction memory i, uint256 gross, bytes32 hash)
        internal
        override
    {
        Position storage p = _positions[i.route];
        address vault = address(p.vault.target);
        if (p.deposit) emit EarnDeposit(i.ref, vault, r.input, amount, amount, gross, hash);
        else emit EarnRedeem(i.ref, vault, r.output, amount, gross, gross, hash);
    }
}
