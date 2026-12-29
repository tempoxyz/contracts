// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

import { ERC165Checker } from "@openzeppelin/contracts/utils/introspection/ERC165Checker.sol";
import { StdPrecompiles } from "tempo-std/StdPrecompiles.sol";

import { IEarnEngineRedeem } from "../interfaces/earn/engines/IEarnEngineRedeem.sol";
import { IEarnVault } from "../interfaces/earn/IEarnVault.sol";
import { IPropAMMPriceOracle, IPropAMMVenue } from "../interfaces/external/propamm/IPropAMMVenue.sol";
import { EarnTerms, IZoneEndpoint, Instruction, Route } from "../interfaces/endpoints/IZoneEndpoint.sol";
import { ZoneEndpoint } from "./ZoneEndpoint.sol";

/// @notice One Earn gateway for many Zones, orgs and vaults. Deposit and redemption are independent routes.
/// @dev A route pins the vault and pool, not the vault's engine or the pool's oracle, which each callback uses as
///      they are. Exact balance checks, not rereads, decide whether a callback settles.
contract EarnEndpoint is ZoneEndpoint {
    /// @dev asset is the vault's, read once: an EarnVault's asset and share never change.
    struct Position {
        IEarnVault vault;
        address asset;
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
        return abi.encode(EarnTerms(address(p.vault), address(p.pool)));
    }

    /// @dev A route whose output is the vault's share deposits; one whose input is the share redeems. The other
    ///      side is cash: the vault's asset, or with a pool the pool's other token.
    function _configure(bytes32 id, Route calldata r, bytes calldata encoded) internal override {
        if (encoded.length != 64 || r.input == r.output) revert InvalidRoute();
        EarnTerms memory t = abi.decode(encoded, (EarnTerms));
        IEarnVault vault = IEarnVault(t.vault);
        IPropAMMVenue pool = IPropAMMVenue(t.pool);
        bool deposit = r.output == vault.earnShare();
        (address share, address cash) = deposit ? (r.output, r.input) : (r.input, r.output);
        address asset = vault.asset();
        if (
            asset == share || !StdPrecompiles.TIP20_FACTORY.isTIP20(asset) || vault.engine().code.length == 0
                || vault.earnShare() != share
        ) revert InvalidRoute();
        // Not every engine redeems at once. A later engine that cannot makes the vault revert, and the input
        // bounces; this only refuses a route that could never settle.
        if (!deposit && !ERC165Checker.supportsInterface(vault.engine(), type(IEarnEngineRedeem).interfaceId)) {
            revert InvalidRoute();
        }
        // No pool iff the cash is already the asset. Otherwise the pool trades exactly that pair.
        if (asset == cash ? address(pool) != address(0) : !_pairs(pool, asset, cash)) revert InvalidRoute();
        _positions[id] = Position(vault, asset, pool, deposit);
    }

    function _pairs(IPropAMMVenue pool, address a, address b) private view returns (bool) {
        if (address(pool) == address(0)) return false;
        address base = pool.baseToken();
        address quote = pool.quoteToken();
        return (base == a && quote == b) || (base == b && quote == a);
    }

    function _clear(bytes32 id) internal override {
        delete _positions[id];
    }

    function _execute(Route memory r, uint128 amount, Instruction memory i) internal override returns (uint256 out) {
        if (i.payment != 0) revert InvalidInstruction();
        Position memory p = _positions[i.route];
        bool convert = address(p.pool) != address(0);
        // With a pool, the asset is only passed through: it must end where it started. Without one, the asset is
        // the route's input or output, which the settlement checks.
        uint256 base = convert ? _balance(p.asset) : 0;
        if (p.deposit) {
            if (convert) _swap(p.pool, r.input, amount, i.route, i.ref);
            _approve(p.asset, address(p.vault), amount);
            out = p.vault.deposit(amount, address(this), i.minNet);
            _spent(p.asset, address(p.vault));
        } else {
            // The settlement check enforces minNet plus the fee. Conversion is at par, so this is a floor.
            _approve(r.input, address(p.vault), amount);
            out = p.vault.redeem(amount, address(this), i.minNet);
            _spent(r.input, address(p.vault));
            if (convert) _swap(p.pool, p.asset, out, i.route, i.ref);
        }
        if (convert && _balance(p.asset) != base) revert IncorrectAmount();
    }

    /// @dev Exactly par in the current oracle's decimals with zero tolerance, and the full amount out, which the
    ///      pool enforces and this repeats. The route ID is the pool customer: every route is one Portal and org, so
    ///      rounding credit, which a fill at par never leaves, cannot pass between orgs. The pool must pull exactly
    ///      amount; the caller's balance checks decide whether exactly amount came back.
    function _swap(IPropAMMVenue pool, address from, uint256 amount, bytes32 customer, bytes32 ref) private {
        // TIP-20 decimals are fixed, so par needs no decimal check.
        uint256 par = 10 ** uint256(IPropAMMPriceOracle(pool.oracle()).decimals());
        _approve(from, address(pool), amount);
        uint256 out = pool.swapExactInput(
            pool.baseToken() == from, amount, amount, address(this), customer, ref, block.timestamp, par, 0, 0
        );
        _spent(from, address(pool));
        if (out != amount) revert IncorrectAmount();
    }

    function _record(Route memory r, uint128 amount, Instruction memory i, uint256 gross, bytes32 hash)
        internal
        override
    {
        Position storage p = _positions[i.route];
        address vault = address(p.vault);
        if (p.deposit) emit EarnDeposit(i.ref, vault, r.input, amount, amount, gross, hash);
        else emit EarnRedeem(i.ref, vault, r.output, amount, gross, gross, hash);
    }
}
