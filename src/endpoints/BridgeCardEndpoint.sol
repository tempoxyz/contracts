// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

import { ERC165Checker } from "@openzeppelin/contracts/utils/introspection/ERC165Checker.sol";
import { LibClone } from "solady/utils/LibClone.sol";
import { StdPrecompiles } from "tempo-std/StdPrecompiles.sol";
import { ITIP20 } from "tempo-std/interfaces/ITIP20.sol";

import { IEarnEngineExactWithdraw } from "../interfaces/earn/engines/IEarnEngineExactWithdraw.sol";
import { IEarnVault } from "../interfaces/earn/IEarnVault.sol";
import { IPropAMMVenue } from "../interfaces/external/propamm/IPropAMMVenue.sol";
import { CardTerms, IZoneEndpoint, Instruction, Route } from "../interfaces/endpoints/IZoneEndpoint.sol";
import { ZoneEndpoint } from "./ZoneEndpoint.sol";
import { VaultEndpoint } from "./VaultEndpoint.sol";
import { Spend } from "../spend/providers/bridge/interfaces/IBridgeSpender.sol";
import {
    IBridgeSpenderClone,
    IBridgeSpenderFactory
} from "../spend/providers/bridge/interfaces/IBridgeSpenderFactory.sol";

/// @notice Pays an exact amount through an existing program's TS handler and returns change to the source Zone.
/// @dev The endpoint, not an account or a CardSpender, is the clone's payer. The holder's withdrawal sets the payment.
///      A route pins the program, settlement account, vault and pool. Bridge's handler and clone implementation
///      are its own to replace: each callback reads the factory's current state, and exact balance checks decide
///      what was paid.
contract BridgeCardEndpoint is VaultEndpoint {
    struct Program {
        bytes32 spenderId;
        address destination;
        address token;
        Vault vault;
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
        return abi.encode(CardTerms(p.spenderId, p.destination, address(p.vault.target), address(p.pool)));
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
            p.vault = _vault(vault, r.input);
            p.token = address(pool) == address(0) ? p.vault.asset : _counterpart(pool, p.vault.asset);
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
        _checkProgram(p, clone, r.input);
        _programs[id] = p;
    }

    function _checkProgram(Program memory p, address clone, address input) private view {
        if (
            factory.paused() || factory.getSpenderAddress(p.spenderId) != clone
                || !factory.isAuthorizedDestination(p.spenderId, p.destination)
        ) revert InvalidRoute();
        if (address(p.vault.target) != address(0)) {
            _checkVault(p.vault, input);
            (bool ok, bytes memory data) = clone.staticcall(
                abi.encodeCall(IBridgeSpenderClone.publicGetCall, (abi.encodePacked("TSGV", address(p.vault.target))))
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
        _checkProgram(p, clone, r.input);
        // Reserve the full fee cap, not just today's fee. A cheaper return must not increase buying power.
        uint256 reserve = uint256(i.minNet) + i.feeCap;
        if (i.payment == 0 || amount <= reserve) revert IncorrectAmount();
        uint256 cap = amount - reserve;
        bool shares = address(p.vault.target) != address(0);
        uint256 cost = shares ? p.vault.target.previewWithdraw(i.payment) : i.payment;
        if (cost > cap) revert IncorrectAmount();

        uint256 beforeInput = _balance(r.input);
        uint256 beforeClone = ITIP20(r.input).balanceOf(clone);
        uint256 beforePayee = ITIP20(p.token).balanceOf(p.destination);
        // A stablecoin card's payment token is its input, checked below.
        uint256 beforeToken = shares ? _balance(p.token) : 0;
        if (address(p.pool) != address(0)) {
            _convertAndPay(p, clone, r.input, i, cost);
        } else {
            _pay(p, clone, r.input, i, cost, shares);
        }
        // A share debit may cost less than quoted, never more. A stable debit must equal the payment.
        uint256 used = beforeInput - _balance(r.input);
        if (
            used == 0 || used > cost || (!shares && used != i.payment) || (shares && _balance(p.token) != beforeToken)
                || ITIP20(r.input).balanceOf(clone) != beforeClone
                || ITIP20(p.token).balanceOf(p.destination) != beforePayee + i.payment
        ) revert IncorrectAmount();
        return amount - used;
    }

    function _convertAndPay(Program memory p, address clone, address share, Instruction memory i, uint256 cost)
        private
    {
        uint256 beforeAsset = _balance(p.vault.asset);
        uint256 beforeShares = _balance(share);
        IEarnVault vault = p.vault.target;
        _approve(share, address(vault), cost);
        uint256 used = vault.withdrawExact(i.payment, address(this), cost);
        if (used < cost) _approve(share, address(vault), 0);
        _spent(share, address(vault));
        if (
            used == 0 || used > cost || _balance(share) != beforeShares - used
                || _balance(p.vault.asset) != beforeAsset + i.payment
        ) revert IncorrectAmount();
        _convert(p.pool, p.vault.asset, p.token, i.payment, i.route, i.ref);
        // The vault's engine and the pool ran their code since the first check, so check again.
        _checkProgram(p, clone, share);
        _pay(p, clone, p.token, i, i.payment, false);
    }

    function _pay(Program memory p, address clone, address input, Instruction memory i, uint256 cost, bool shares)
        private
    {
        Spend memory s = Spend({
            spenderId: p.spenderId,
            token: p.token,
            amount: i.payment,
            destination: p.destination,
            vault: shares ? address(p.vault.target) : address(0),
            fromVault: shares ? i.payment : 0,
            maxShares: shares ? cost : 0,
            ref: i.ref
        });
        _approve(input, clone, cost);
        IBridgeSpenderClone(clone).publicCall(abi.encodePacked("TSPS", abi.encode(s)));
        _spent(input, clone);
    }
}
