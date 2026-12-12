// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

import { IBeacon } from "@openzeppelin/contracts/proxy/beacon/IBeacon.sol";
import { LibClone } from "solady/utils/LibClone.sol";
import { StdPrecompiles } from "tempo-std/StdPrecompiles.sol";
import { ITIP20 } from "tempo-std/interfaces/ITIP20.sol";

import { IEarnVault } from "../../../interfaces/earn/IEarnVault.sol";
import { IZoneFactory, ZONE_FACTORY_ADDRESS } from "../../../interfaces/external/tempo/IZone.sol";
import { IActionAdmission } from "../../../interfaces/zone/IZoneAction.sol";
import { ZoneAction } from "../../../zone/actions/ZoneAction.sol";
import { Spend } from "./interfaces/IBridgeSpender.sol";
import { IBridgeSpenderClone, IBridgeSpenderFactory } from "./interfaces/IBridgeSpenderFactory.sol";

/// @notice Pays one literal settlement account through one Bridge program and its TS handler.
/// @dev Deploy separate receivers for stablecoin and share funding. The same Zone permission must never buy
///      the right to select a vault, route, program or destination. The receiver is the payer in the clone's logs.
contract BridgeAction is ZoneAction {
    struct Program {
        IBridgeSpenderFactory factory;
        bytes32 id;
        address destination;
    }

    IBridgeSpenderFactory public immutable factory;
    bytes32 public immutable programId;
    address public immutable destination;
    address public immutable clone;
    address public immutable handler;
    address public immutable delegator;
    /// @notice Stablecoin actually delivered; for shares this is the vault asset.
    address public immutable asset;
    IEarnVault public immutable vault;
    address public immutable engine;

    error InvalidProgram();
    error InvalidFunding();

    /// @param token The only input. For a stable payment this is the settlement token, otherwise the EarnShare.
    /// @param vault_ Zero for stable payments. For shares the program must already have admitted this exact vault.
    constructor(Program memory program, address token, IEarnVault vault_, IActionAdmission gate)
        ZoneAction(token, token, gate, address(0), _payouts(program, vault_))
    {
        if (address(gate).code.length == 0) revert InvalidProgram();
        factory = program.factory;
        programId = program.id;
        destination = program.destination;
        clone = factory.getSpenderAddress(programId);
        if (
            clone.code.length == 0
                || clone
                    != LibClone.predictDeterministicAddressERC1967BeaconProxy(
                        address(factory), programId, address(factory)
                    ) || destination == address(0) || destination == address(this) || destination == clone
                || StdPrecompiles.ADDRESS_REGISTRY.isVirtualAddress(destination)
                || IZoneFactory(ZONE_FACTORY_ADDRESS).isZonePortal(destination)
        ) revert InvalidProgram();

        handler = factory.getSpenderHandlerWithCheckedPermissions("TS", clone);
        delegator = IBeacon(address(factory)).implementation();
        if (handler.code.length == 0 || delegator.code.length == 0) revert InvalidProgram();
        vault = vault_;
        if (address(vault_) == address(0)) {
            asset = inputToken;
        } else {
            asset = vault_.asset();
            engine = vault_.engine();
            if (engine.code.length == 0 || asset == token || !StdPrecompiles.TIP20_FACTORY.isTIP20(asset)) {
                revert InvalidFunding();
            }
        }
        _checkProgram();
    }

    function _payouts(Program memory program, IEarnVault vault_) private view returns (address[] memory senders) {
        // Only the share handler can return overestimated shares to its caller.
        if (address(vault_) == address(0)) return new address[](0);
        senders = new address[](1);
        senders[0] = program.factory.getSpenderAddress(program.id);
    }

    /// @dev Both funding modes encode (Terms, uint128 payment, uint128 maxInput).
    function _execute(uint128 amount, bytes32 ref, bytes calldata args) internal override returns (uint256, uint128) {
        if (args.length != 64) revert InvalidTerms();
        (uint128 payment, uint128 maxInput) = abi.decode(args, (uint128, uint128));
        bool shares = address(vault) != address(0);
        // Never let a changing preview turn a share payment into an exact, no-return one.
        if (payment == 0 || (shares ? maxInput >= amount : maxInput != payment || payment > amount)) {
            revert InvalidTerms();
        }
        _checkProgram();
        uint256 required = shares ? vault.previewWithdraw(payment) : payment;
        if (required == 0 || required > maxInput) revert InvalidFunding();

        uint256 beforeInput = _balance(inputToken);
        uint256 beforeClone = ITIP20(inputToken).balanceOf(clone);
        uint256 beforePayee = ITIP20(asset).balanceOf(destination);
        Spend memory spend = Spend({
            spenderId: programId,
            token: asset,
            amount: payment,
            destination: destination,
            vault: address(vault),
            fromVault: shares ? payment : 0,
            maxShares: shares ? maxInput : 0,
            ref: ref
        });

        _approve(inputToken, clone, required);
        IBridgeSpenderClone(clone).publicCall(abi.encodePacked("TSPS", abi.encode(spend)));
        _checkSpent(inputToken, clone);
        _checkProgram();

        uint256 spent = beforeInput - _balance(inputToken);
        if (
            (shares ? spent > required : spent != payment)
                || ITIP20(asset).balanceOf(destination) != beforePayee + payment
                || ITIP20(inputToken).balanceOf(clone) != beforeClone
        ) revert UnexpectedBalance();
        return (amount - spent, 0);
    }

    function _checkProgram() private view {
        if (
            factory.paused() || factory.getSpenderAddress(programId) != clone
                || factory.getSpenderHandlerWithCheckedPermissions("TS", clone) != handler
                || IBeacon(address(factory)).implementation() != delegator
                || !factory.isAuthorizedDestination(programId, destination)
        ) revert InvalidProgram();

        if (address(vault) == address(0)) return;
        if (vault.asset() != asset || vault.earnShare() != inputToken || vault.engine() != engine) {
            revert InvalidFunding();
        }
        (bool ok, bytes memory data) = clone.staticcall(
            abi.encodeCall(IBridgeSpenderClone.publicGetCall, (abi.encodePacked("TSGV", address(vault))))
        );
        if (!ok || !abi.decode(abi.decode(data, (bytes)), (bool))) revert InvalidFunding();
    }
}
