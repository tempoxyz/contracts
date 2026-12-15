// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

import { IBeacon } from "@openzeppelin/contracts/proxy/beacon/IBeacon.sol";
import { LibClone } from "solady/utils/LibClone.sol";
import { StdPrecompiles } from "tempo-std/StdPrecompiles.sol";
import { ITIP20 } from "tempo-std/interfaces/ITIP20.sol";

import { IEarnVault } from "../../../interfaces/earn/IEarnVault.sol";
import { IPropAMMVenue } from "../../../interfaces/external/propamm/IPropAMMVenue.sol";
import { Order, Route } from "../../../interfaces/zone/IZoneEndpoint.sol";
import { ZoneEndpoint } from "../../../zone/endpoints/ZoneEndpoint.sol";
import { VaultEndpoint } from "../../../zone/endpoints/VaultEndpoint.sol";
import { Spend } from "./interfaces/IBridgeSpender.sol";
import { IBridgeSpenderClone, IBridgeSpenderFactory } from "./interfaces/IBridgeSpenderFactory.sol";

/// @notice Pays an exact amount through an existing program's TS handler and returns change to the source Zone.
/// @dev The endpoint, not an account or a CardSpender, is the clone's payer. The checker is mandatory.
contract BridgeCardEndpoint is VaultEndpoint {
    struct Program {
        bytes32 id;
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

    event Paid(
        bytes32 indexed id,
        bytes32 indexed ref,
        address indexed clone,
        uint256 used,
        uint256 change,
        bytes32 zoneDepositHash
    );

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
        id = _installProgram(r, p, programId, destination, token, version);
        _allowPayout(id, token);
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
            r.input != r.output || r.checker == address(0) || !StdPrecompiles.TIP20_FACTORY.isTIP20(token)
                || destination == address(0) || destination == address(this) || FACTORY.isZonePortal(destination)
                || StdPrecompiles.ADDRESS_REGISTRY.isVirtualAddress(destination)
        ) revert InvalidRoute();

        p.id = programId;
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
        _checkProgram(p, r.input);
        address intermediate = address(p.conversion.pool) == address(0) ? address(0) : p.vault.asset;
        id = _install(r, intermediate, keccak256(abi.encode(p)), version);
        _programs[id] = p;
    }

    function _checkProgram(Program memory p, address input) private view {
        if (
            factory.paused() || factory.getSpenderAddress(p.id) != p.clone
                || factory.getSpenderHandlerWithCheckedPermissions("TS", p.clone) != p.handler
                || IBeacon(address(factory)).implementation() != p.delegator
                || !factory.isAuthorizedDestination(p.id, p.destination)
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

    /// @dev An authorization stays consumed across funding modes, route versions, orgs and Portals.
    function _scope(bytes32 id) internal view override returns (bytes32) {
        return _programs[id].id;
    }

    function _execute(Route memory r, uint128 amount, Order memory o) internal override returns (uint256) {
        Program memory p = _programs[o.id];
        _checkProgram(p, r.input);
        // Reserve the full fee cap, not just today's fee. A cheaper return must not increase buying power.
        uint256 reserve = uint256(o.minNet) + o.feeCap;
        if (o.quote == 0 || amount <= reserve) revert IncorrectAmount();
        uint256 cap = amount - reserve;
        bool shares = address(p.vault.target) != address(0);
        if (o.minNet == 0 && (shares || o.quote != amount)) revert InvalidOrder();
        uint256 cost = shares ? p.vault.target.previewWithdraw(o.quote) : o.quote;
        if (cost == 0 || cost > cap) revert IncorrectAmount();

        uint256 beforeInput = _balance(r.input);
        uint256 beforeClone = ITIP20(r.input).balanceOf(p.clone);
        uint256 beforePayee = ITIP20(p.token).balanceOf(p.destination);
        if (address(p.conversion.pool) != address(0)) {
            _convertAndPay(p, r.input, o, cost);
        } else {
            _pay(p, r.input, o, cost, shares);
        }
        _checkProgram(p, r.input);
        uint256 used = beforeInput - _balance(r.input);
        if (
            used == 0 || (shares ? used > cost : used != o.quote) || ITIP20(r.input).balanceOf(p.clone) != beforeClone
                || ITIP20(p.token).balanceOf(p.destination) != beforePayee + o.quote
        ) revert IncorrectAmount();
        return amount - used;
    }

    function _convertAndPay(Program memory p, address share, Order memory o, uint256 cost) private {
        uint256 beforeAsset = _balance(p.vault.asset);
        uint256 beforeToken = _balance(p.token);
        uint256 beforeShares = _balance(share);
        IEarnVault vault = p.vault.target;
        _approve(share, address(vault), cost);
        uint256 used = vault.withdrawExact(o.quote, address(this), cost);
        if (used < cost) _approve(share, address(vault), 0);
        _spent(share, address(vault));
        if (
            used == 0 || used > cost || _balance(share) != beforeShares - used
                || _balance(p.vault.asset) != beforeAsset + o.quote
        ) revert IncorrectAmount();
        _convert(p.conversion, p.vault.asset, p.token, o.quote, o.ref);
        _pay(p, p.token, o, o.quote, false);
        if (_balance(p.token) != beforeToken || _balance(p.vault.asset) != beforeAsset) revert IncorrectAmount();
    }

    function _pay(Program memory p, address input, Order memory o, uint256 cost, bool shares) private {
        Spend memory s = Spend({
            spenderId: p.id,
            token: p.token,
            amount: o.quote,
            destination: p.destination,
            vault: shares ? address(p.vault.target) : address(0),
            fromVault: shares ? o.quote : 0,
            maxShares: shares ? cost : 0,
            ref: o.ref
        });
        _approve(input, p.clone, cost);
        IBridgeSpenderClone(p.clone).publicCall(abi.encodePacked("TSPS", abi.encode(s)));
        _spent(input, p.clone);
    }

    function _record(Route memory, uint128 amount, Order memory o, uint256 change, bytes32 hash) internal override {
        emit Paid(o.id, o.ref, _programs[o.id].clone, amount - change, change, hash);
    }
}
