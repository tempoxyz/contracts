// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

import { IBeacon } from "@openzeppelin/contracts/proxy/beacon/IBeacon.sol";
import { ERC165Checker } from "@openzeppelin/contracts/utils/introspection/ERC165Checker.sol";
import { LibClone } from "solady/utils/LibClone.sol";
import { StdPrecompiles } from "tempo-std/StdPrecompiles.sol";
import { ITIP20 } from "tempo-std/interfaces/ITIP20.sol";

import { IEarnEngineExactWithdraw } from "../../../interfaces/earn/engines/IEarnEngineExactWithdraw.sol";
import { IEarnVault } from "../../../interfaces/earn/IEarnVault.sol";
import { IPropAMMVenue } from "../../../interfaces/external/propamm/IPropAMMVenue.sol";
import { Instruction, Route } from "../../../interfaces/zone/IZoneEndpoint.sol";
import { ZoneEndpoint } from "../../../zone/endpoints/ZoneEndpoint.sol";
import { VaultEndpoint } from "../../../zone/endpoints/VaultEndpoint.sol";
import { Spend } from "./interfaces/IBridgeSpender.sol";
import { IBridgeSpenderClone, IBridgeSpenderFactory } from "./interfaces/IBridgeSpenderFactory.sol";

/// @notice Pays an exact amount through an existing program's TS handler and returns change to the source Zone.
/// @dev The endpoint, not an account or a CardSpender, is the clone's payer. The holder's withdrawal sets the payment.
contract BridgeCardEndpoint is VaultEndpoint {
    struct Program {
        bytes32 spenderId;
        address destination;
        address token;
        address clone;
        address handler;
        address delegator;
        Vault vault;
        Conversion conversion;
    }

    IBridgeSpenderFactory public immutable factory;
    mapping(bytes32 id => Program) private _programs;

    constructor(address operator_, IBridgeSpenderFactory factory_) ZoneEndpoint(operator_) {
        if (address(factory_).code.length == 0) revert InvalidRoute();
        factory = factory_;
    }

    function program(bytes32 id) external view returns (Program memory) {
        return _programs[id];
    }

    /// @notice Zero vault for stablecoin, otherwise the program must settle in the vault asset.
    function registerProgram(
        Route calldata r,
        bytes32 programId,
        address destination,
        address token,
        IEarnVault vault,
        bytes32 version
    ) external onlyOperator returns (bytes32 id) {
        Program memory p;
        if (address(vault) == address(0)) {
            if (r.input != token) revert InvalidRoute();
        } else {
            p.vault = _vault(vault, r.input);
            if (p.vault.asset != token) revert InvalidRoute();
        }
        return _installProgram(r, p, programId, destination, token, version);
    }

    /// @notice Explicitly different accounting: redeem, convert at par, then a *stablecoin* TS payment.
    /// @dev The program must admit the vault even though the clone sees only the stablecoin leg.
    function registerConvertedProgram(
        Route calldata r,
        bytes32 programId,
        address destination,
        address token,
        IEarnVault vault,
        IPropAMMVenue pool,
        bytes32 customerId,
        bytes32 version
    ) external onlyOperator returns (bytes32 id) {
        Program memory p;
        p.vault = _vault(vault, r.input);
        if (p.vault.asset == token || r.input == token) revert InvalidRoute();
        p.conversion = _conversion(p.vault.asset, token, pool, customerId);
        _bindCustomer(p.conversion, r.portal, r.org);
        return _installProgram(r, p, programId, destination, token, version);
    }

    function _installProgram(
        Route calldata r,
        Program memory p,
        bytes32 programId,
        address destination,
        address token,
        bytes32 version
    ) private returns (bytes32 id) {
        if (
            programId == bytes32(0) || r.input != r.output || !StdPrecompiles.TIP20_FACTORY.isTIP20(token)
                || !_literalRecipient(destination)
        ) revert InvalidRoute();

        p.spenderId = programId;
        p.token = token;
        p.destination = destination;
        p.clone = LibClone.predictDeterministicAddressERC1967BeaconProxy(address(factory), programId, address(factory));
        p.handler = factory.getSpenderHandlerWithCheckedPermissions("TS", p.clone);
        p.delegator = IBeacon(address(factory)).implementation();
        if (
            p.clone == destination || p.clone.code.length == 0 || p.handler.code.length == 0
                || p.delegator.code.length == 0
        ) {
            revert InvalidRoute();
        }
        // TS predicts the payer's clone from its own factory, so a handler built for another factory pays no
        // program here. The route pins the handler, so checking once is enough.
        if (_handlerFactory(p.handler) != address(factory)) revert InvalidRoute();
        // Every share-funded payment withdraws an exact amount, which not every engine supports. The route pins
        // the engine, so checking once is enough.
        if (
            address(p.vault.target) != address(0)
                && !ERC165Checker.supportsInterface(p.vault.engine, type(IEarnEngineExactWithdraw).interfaceId)
        ) revert InvalidRoute();
        _checkProgram(p, r.input);
        id = _install(r, keccak256(abi.encode(p)), version);
        _programs[id] = p;
    }

    function _checkProgram(Program memory p, address input) private view {
        if (
            factory.paused() || factory.getSpenderAddress(p.spenderId) != p.clone
                || factory.getSpenderHandlerWithCheckedPermissions("TS", p.clone) != p.handler
                || IBeacon(address(factory)).implementation() != p.delegator
                || !factory.isAuthorizedDestination(p.spenderId, p.destination)
        ) revert InvalidRoute();
        if (address(p.vault.target) != address(0)) {
            _checkVault(p.vault, input);
            (bool ok, bytes memory data) = p.clone
                .staticcall(
                    abi.encodeCall(
                        IBridgeSpenderClone.publicGetCall, (abi.encodePacked("TSGV", address(p.vault.target)))
                    )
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

    /// @dev An authorization stays consumed across funding modes, route versions, orgs and Portals. Any org with
    ///      a route to the program can use a reference, so isSettled is true for routes that never paid it.
    function _scope(bytes32 id) internal view override returns (bytes32) {
        return _programs[id].spenderId;
    }

    function _execute(Route memory r, uint128 amount, Instruction memory i) internal override returns (uint256) {
        Program memory p = _programs[i.route];
        _checkProgram(p, r.input);
        // Reserve the full fee cap, not just today's fee. A cheaper return must not increase buying power.
        uint256 reserve = uint256(i.minNet) + i.feeCap;
        if (i.payment == 0 || amount <= reserve) revert IncorrectAmount();
        uint256 cap = amount - reserve;
        bool shares = address(p.vault.target) != address(0);
        uint256 cost = shares ? p.vault.target.previewWithdraw(i.payment) : i.payment;
        if (cost > cap) revert IncorrectAmount();

        uint256 beforeInput = _balance(r.input);
        uint256 beforeClone = ITIP20(r.input).balanceOf(p.clone);
        uint256 beforePayee = ITIP20(p.token).balanceOf(p.destination);
        // A stablecoin card's payment token is its input, checked below.
        uint256 beforeToken = shares ? _balance(p.token) : 0;
        if (address(p.conversion.pool) != address(0)) {
            _convertAndPay(p, r.input, i, cost);
        } else {
            _pay(p, r.input, i, cost, shares);
        }
        // A share debit may cost less than quoted, never more. A stable debit must equal the payment.
        uint256 used = beforeInput - _balance(r.input);
        if (
            used == 0 || used > cost || (!shares && used != i.payment) || (shares && _balance(p.token) != beforeToken)
                || ITIP20(r.input).balanceOf(p.clone) != beforeClone
                || ITIP20(p.token).balanceOf(p.destination) != beforePayee + i.payment
        ) revert IncorrectAmount();
        return amount - used;
    }

    function _convertAndPay(Program memory p, address share, Instruction memory i, uint256 cost) private {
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
        _convert(p.conversion, p.vault.asset, p.token, i.payment, i.ref);
        // The vault's engine and the pool ran their code since the first check, so check the pins again.
        _checkProgram(p, share);
        _pay(p, p.token, i, i.payment, false);
    }

    function _pay(Program memory p, address input, Instruction memory i, uint256 cost, bool shares) private {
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
        _approve(input, p.clone, cost);
        IBridgeSpenderClone(p.clone).publicCall(abi.encodePacked("TSPS", abi.encode(s)));
        _spent(input, p.clone);
    }
}
