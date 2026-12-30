// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

import { ERC165Checker } from "@openzeppelin/contracts/utils/introspection/ERC165Checker.sol";
import { LibClone } from "solady/utils/LibClone.sol";
import { StdPrecompiles } from "tempo-std/StdPrecompiles.sol";
import { ITIP20 } from "tempo-std/interfaces/ITIP20.sol";

import { IEarnEngineExactWithdraw } from "../interfaces/earn/engines/IEarnEngineExactWithdraw.sol";
import { IEarnVault } from "../interfaces/earn/IEarnVault.sol";
import { IPropAMMPriceOracle, IPropAMMVenue } from "../interfaces/external/propamm/IPropAMMVenue.sol";
import { CardTerms, IZoneEndpoint, Instruction, Route } from "../interfaces/endpoints/IZoneEndpoint.sol";
import { ZoneEndpoint } from "./ZoneEndpoint.sol";
import { Spend } from "../spend/providers/bridge/interfaces/IBridgeSpender.sol";
import {
    IBridgeSpenderClone,
    IBridgeSpenderFactory
} from "../spend/providers/bridge/interfaces/IBridgeSpenderFactory.sol";

/// @notice Pays an exact amount through an existing program's TS handler and returns change to the source Zone.
/// @dev The endpoint, not an account or a CardSpender, is the clone's payer. The holder's withdrawal sets the payment.
///      A route pins the program, settlement account, vault and pool. Bridge's handler and clone implementation
///      are its own to replace: each callback reads the factory's current state, and exact balance checks decide
///      what was paid. The same holds for the vault's engine and the pool's oracle.
contract BridgeCardEndpoint is ZoneEndpoint {
    /// @dev asset is the vault's, read once: an EarnVault's asset and share never change.
    struct Program {
        bytes32 spenderId;
        address destination;
        address token;
        IEarnVault vault;
        address asset;
        IPropAMMVenue pool;
    }

    IBridgeSpenderFactory public immutable factory;
    mapping(bytes32 id => Program) private _programs;

    constructor(address operator_, IBridgeSpenderFactory factory_) ZoneEndpoint(operator_) {
        if (address(factory_).code.length == 0) revert InvalidRoute();
        factory = factory_;
    }

    /// @notice What the terms resolve to, including the settlement token.
    function program(bytes32 id) external view returns (Program memory) {
        return _programs[id];
    }

    /// @inheritdoc IZoneEndpoint
    function terms(bytes32 id) external view returns (bytes memory) {
        Program storage p = _programs[id];
        return abi.encode(CardTerms(p.spenderId, p.destination, address(p.vault), address(p.pool)));
    }

    /// @notice The program's clone, which the factory derives from its ID.
    function cloneOf(bytes32 programId) public view returns (address) {
        return LibClone.predictDeterministicAddressERC1967BeaconProxy(address(factory), programId, address(factory));
    }

    /// @dev Three funding modes, set by vault and pool (see CardTerms). The settlement token follows from them.
    ///      A converted program must admit the vault even though the clone sees only the stablecoin leg.
    function _configure(bytes32 id, Route calldata r, bytes calldata encoded) internal override {
        if (encoded.length != 128) revert InvalidRoute();
        CardTerms memory t = abi.decode(encoded, (CardTerms));
        if (t.program == bytes32(0) || r.input != r.output || !_literalRecipient(t.destination)) {
            revert InvalidRoute();
        }
        IEarnVault vault = IEarnVault(t.vault);
        IPropAMMVenue pool = IPropAMMVenue(t.pool);
        Program memory p;
        p.spenderId = t.program;
        p.destination = t.destination;
        p.pool = pool;
        if (address(vault) == address(0)) {
            if (address(pool) != address(0)) revert InvalidRoute();
            p.token = r.input;
        } else {
            p.vault = vault;
            p.asset = vault.asset();
            if (
                p.asset == r.input || !StdPrecompiles.TIP20_FACTORY.isTIP20(p.asset) || vault.engine().code.length == 0
                    || vault.earnShare() != r.input
            ) revert InvalidRoute();
            p.token = address(pool) == address(0) ? p.asset : _counterpart(pool, p.asset);
            if (p.token == r.input || !StdPrecompiles.TIP20_FACTORY.isTIP20(p.token)) revert InvalidRoute();
            // Every share-funded payment withdraws an exact amount. A later engine that cannot makes the vault
            // revert, and the input bounces; this only refuses a route that could never settle.
            if (!ERC165Checker.supportsInterface(vault.engine(), type(IEarnEngineExactWithdraw).interfaceId)) {
                revert InvalidRoute();
            }
        }
        address clone = cloneOf(t.program);
        address handler = factory.getSpenderHandlerWithCheckedPermissions("TS", clone);
        // TS predicts the payer's clone from its own factory, so a handler built for another factory pays no
        // program here. Refuse a route that could not settle today; later changes are Bridge's to make.
        if (
            clone == t.destination || clone.code.length == 0 || handler.code.length == 0
                || _handlerFactory(handler) != address(factory)
        ) revert InvalidRoute();
        _checkProgram(p, clone);
        _programs[id] = p;
    }

    /// @dev The pool's other token, which a converted route settles in.
    function _counterpart(IPropAMMVenue pool, address asset) private view returns (address) {
        address base = pool.baseToken();
        address quote = pool.quoteToken();
        if (base == asset) return quote;
        if (quote == asset) return base;
        revert InvalidRoute();
    }

    function _checkProgram(Program memory p, address clone) private view {
        if (
            factory.paused() || factory.getSpenderAddress(p.spenderId) != clone
                || !factory.isAuthorizedDestination(p.spenderId, p.destination)
        ) revert InvalidRoute();
        if (address(p.vault) != address(0)) {
            (bool ok, bytes memory data) = clone.staticcall(
                abi.encodeCall(IBridgeSpenderClone.publicGetCall, (abi.encodePacked("TSGV", address(p.vault))))
            );
            if (!ok || !abi.decode(abi.decode(data, (bytes)), (bool))) revert InvalidRoute();
        }
    }

    function _handlerFactory(address handler) private view returns (address) {
        (bool ok, bytes memory data) = handler.staticcall(abi.encodeWithSignature("FACTORY()"));
        if (!ok || data.length != 32) return address(0);
        uint256 word = abi.decode(data, (uint256));
        // casting to 'uint160' is safe because the upper 96 bits are checked to be zero
        // forge-lint: disable-next-line(unsafe-typecast)
        return word >> 160 == 0 ? address(uint160(word)) : address(0);
    }

    function _clear(bytes32 id) internal override {
        delete _programs[id];
    }

    /// @dev An authorization stays consumed across funding modes, registrations, orgs and Portals. Any org with
    ///      a route to the program can use a reference, so isSettled is true for routes that never paid it.
    function _scope(bytes32 id) internal view override returns (bytes32) {
        return _programs[id].spenderId;
    }

    function _execute(Route memory r, uint128 amount, Instruction memory i) internal override returns (uint256) {
        Program memory p = _programs[i.route];
        address clone = cloneOf(p.spenderId);
        _checkProgram(p, clone);
        // Reserve the full fee cap, not just today's fee. A cheaper return must not increase buying power.
        uint256 reserve = uint256(i.minNet) + i.feeCap;
        if (i.payment == 0 || amount <= reserve) revert IncorrectAmount();
        uint256 cap = amount - reserve;
        bool shares = address(p.vault) != address(0);
        uint256 cost = shares ? p.vault.previewWithdraw(i.payment) : i.payment;
        if (cost > cap) revert IncorrectAmount();

        uint256 beforeInput = _balance(r.input);
        uint256 beforeClone = ITIP20(r.input).balanceOf(clone);
        uint256 beforePayee = ITIP20(p.token).balanceOf(p.destination);
        // A stablecoin card's payment token is its input, checked below.
        uint256 beforeToken = shares ? _balance(p.token) : 0;
        // A converted card's asset only passes through.
        bool convert = address(p.pool) != address(0);
        uint256 beforeAsset = convert ? _balance(p.asset) : 0;
        if (convert) {
            _convertAndPay(p, clone, r.input, i, cost);
        } else {
            _pay(p, clone, r.input, i, cost, shares);
        }
        // A share debit may cost less than quoted, never more. A stable debit must equal the payment.
        uint256 used = beforeInput - _balance(r.input);
        if (
            used == 0 || used > cost || (!shares && used != i.payment) || (shares && _balance(p.token) != beforeToken)
                || (convert && _balance(p.asset) != beforeAsset) || ITIP20(r.input).balanceOf(clone) != beforeClone
                || ITIP20(p.token).balanceOf(p.destination) != beforePayee + i.payment
        ) revert IncorrectAmount();
        return amount - used;
    }

    /// @dev Withdraws the payment in the asset, converts it, then pays in the token. The caller's balance checks
    ///      decide whether the vault delivered exactly the payment and the pool returned it one to one.
    function _convertAndPay(Program memory p, address clone, address share, Instruction memory i, uint256 cost)
        private
    {
        _approve(share, address(p.vault), cost);
        // A debit below the quote leaves more than the standing unit, which this cuts back to it.
        if (p.vault.withdrawExact(i.payment, address(this), cost) < cost) _approve(share, address(p.vault), 0);
        _spent(share, address(p.vault));
        _swap(p.pool, p.asset, i.payment, i.route, i.ref);
        // The vault's engine and the pool ran their code since the first check, so check again.
        _checkProgram(p, clone);
        _pay(p, clone, p.token, i, i.payment, false);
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

    function _pay(Program memory p, address clone, address input, Instruction memory i, uint256 cost, bool shares)
        private
    {
        Spend memory s = Spend({
            spenderId: p.spenderId,
            token: p.token,
            amount: i.payment,
            destination: p.destination,
            vault: shares ? address(p.vault) : address(0),
            fromVault: shares ? i.payment : 0,
            maxShares: shares ? cost : 0,
            ref: i.ref
        });
        _approve(input, clone, cost);
        IBridgeSpenderClone(clone).publicCall(abi.encodePacked("TSPS", abi.encode(s)));
        _spent(input, clone);
    }
}
