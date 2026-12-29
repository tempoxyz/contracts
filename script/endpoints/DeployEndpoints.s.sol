// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

import { Script, console2 } from "forge-std/Script.sol";
import { VmSafe } from "forge-std/Vm.sol";
import { ITIP20 } from "tempo-std/interfaces/ITIP20.sol";
import { StdPrecompiles } from "tempo-std/StdPrecompiles.sol";
import { Role } from "tempo-zones/interfaces/IZone.sol";

import { IEarnVault } from "../../src/interfaces/earn/IEarnVault.sol";
import { IPropAMMVenue } from "../../src/interfaces/external/propamm/IPropAMMVenue.sol";
import { ZONE_MESSENGER_ADDRESS } from "../../src/interfaces/external/tempo/IZone.sol";
import { CardTerms, EarnTerms, IZoneEndpoint, Route } from "../../src/interfaces/endpoints/IZoneEndpoint.sol";
import { BridgeCardEndpoint } from "../../src/endpoints/BridgeCardEndpoint.sol";
import {
    IBridgeSpenderClone,
    IBridgeSpenderFactory
} from "../../src/spend/providers/bridge/interfaces/IBridgeSpenderFactory.sol";
import { EarnEndpoint } from "../../src/endpoints/EarnEndpoint.sol";
import { VaultEndpoint } from "../../src/endpoints/VaultEndpoint.sol";
import { IOrgPortal, ZoneEndpoint } from "../../src/endpoints/ZoneEndpoint.sol";

/// @dev The Portal's admission reads that `plan` makes, beside those the endpoint uses.
interface IPortalSetup is IOrgPortal {
    function isGatewayOpen() external view returns (bool);
    function isAccessEnforced() external view returns (bool);
    function hasRole(address account, Role role) external view returns (bool);
    function admin() external view returns (address);
}

/// @notice Deploys the shared Earn endpoint and, with a Bridge spender factory, the card endpoint, both operated
///         by `operator` from construction. A deployer that is the operator also registers the routes. Otherwise
///         nothing is registered: `run` tries each registration as the operator against the live state, undoes it,
///         and returns the exact calldata for the operator to submit, in order.
///         `run` reads DEPLOYER_PRIVATE_KEY and writes the output file only with `--broadcast`. Forge runs it
///         before anything confirms, so run `verify` against the chain once every route is registered.
///         `plan` tries routes on existing endpoints the same way. Hosted networks release their endpoints
///         (DeployEndpointReleaseScript) and register routes only through `plan` and `verify`.
///         docs/endpoints/design.md#deployment is the runbook.
contract DeployEndpointsScript is Script {
    /// @notice An Earn route: register's arguments with EarnTerms spelled out. A zero pool means no conversion.
    ///         The route's side that is the vault's share sets the direction.
    struct EarnRoute {
        Route route;
        IEarnVault vault;
        IPropAMMVenue pool;
        bytes32 version;
    }

    /// @notice A card route: register's arguments with CardTerms spelled out. The settlement token follows from
    ///         vault and pool.
    struct CardRoute {
        Route route;
        bytes32 programId;
        address destination;
        IEarnVault vault;
        IPropAMMVenue pool;
        bytes32 version;
    }

    struct Input {
        uint256 expectedChainId;
        /// @dev Operates both endpoints from construction. Routes are registered here only if it is the deployer.
        address operator;
        /// @dev Zero deploys no card endpoint.
        IBridgeSpenderFactory spenderFactory;
        EarnRoute[] earn;
        CardRoute[] cards;
        string outputPath;
    }

    /// @dev Route IDs follow the input order. They are known before the operator registers them.
    struct Output {
        EarnEndpoint earn;
        BridgeCardEndpoint cards;
        bytes32[] earnRoutes;
        bytes32[] cardRoutes;
    }

    /// @notice Calls the operator still has to submit: `earn` to the Earn endpoint, `cards` to the card endpoint.
    struct Registrations {
        bytes[] earn;
        bytes[] cards;
    }

    error BindingFailed();
    error NoOperator();
    /// @dev The program does not settle this route now. Its registration stands if the setting is restored.
    error NotSettling(address endpoint, bytes32 id);
    error OperatorMismatch(address endpoint, address operator, address pendingOperator);
    error RouteMismatch(address endpoint, bytes32 id);
    error UnexpectedChain(uint256 actual, uint256 expected);
    /// @dev A prerequisite of the route that registration does not check: `item` names it, `subject` is the
    ///      Portal, token or account it concerns.
    error NotReady(address endpoint, bytes32 id, string item, address subject);

    /// @return out The endpoints and every route's ID.
    /// @return pending The operator's remaining calls. Empty when the deployer is the operator.
    function run(Input calldata input) external returns (Output memory out, Registrations memory pending) {
        _checkInput(input);
        uint256 key = _deployerKey();
        bool direct = input.operator == vm.addr(key);
        Registrations memory calls = _registrations(input);

        vm.startBroadcast(key);
        out.earn = new EarnEndpoint(input.operator);
        if (address(input.spenderFactory) != address(0)) {
            out.cards = new BridgeCardEndpoint(input.operator, input.spenderFactory);
        }
        if (direct) {
            _register(out, calls);
            vm.stopBroadcast();
            _verify(input, out);
        } else {
            vm.stopBroadcast();
            _try(input, out, calls);
            pending = calls;
        }

        _log(out, pending);
        if (_broadcasting()) _write(out, pending, input.outputPath);
        else console2.log("dry run: the output file is written only with --broadcast");
    }

    /// @notice Tries the input's routes on existing endpoints, then reads back each route's prerequisites that
    ///         registration does not check, and reverts with `NotReady` on the first one missing. Sends and writes
    ///         nothing and needs no key. The org's targets live on the Zone, so it cannot read them.
    /// @param input Only the routes to add. The operator and factory are the endpoints' own.
    /// @param cards Zero without a spender factory.
    /// @return out What `verify` takes once the operator has submitted the calls.
    /// @return pending The operator's calls, in order.
    function plan(Input calldata input, EarnEndpoint earn, BridgeCardEndpoint cards)
        external
        returns (Output memory out, Registrations memory pending)
    {
        _checkInput(input);
        (out.earn, out.cards) = (earn, cards);
        pending = _registrations(input);
        _try(input, out, pending);
        _checkSetup(input, out);
        _log(out, pending);
    }

    /// @notice Checks the chain's endpoints and routes against the approved input, and that each card program
    ///         settles its route now. Sends nothing and needs no key.
    /// @param out What `run` wrote to the output file, or what `plan` returned.
    function verify(Input calldata input, Output calldata out) external view {
        _checkInput(input);
        _verify(input, out);
        console2.log("verified", out.earnRoutes.length + out.cardRoutes.length, "routes");
    }

    function _checkInput(Input calldata input) private view {
        if (block.chainid != input.expectedChainId) revert UnexpectedChain(block.chainid, input.expectedChainId);
        if (input.operator == address(0)) revert NoOperator();
        if (address(input.spenderFactory) == address(0) && input.cards.length != 0) revert BindingFailed();
    }

    function _registrations(Input calldata input) private pure returns (Registrations memory calls) {
        calls.earn = new bytes[](input.earn.length);
        for (uint256 n; n < input.earn.length; ++n) {
            EarnRoute calldata e = input.earn[n];
            calls.earn[n] = abi.encodeCall(IZoneEndpoint.register, (e.route, _terms(e), e.version));
        }
        calls.cards = new bytes[](input.cards.length);
        for (uint256 n; n < input.cards.length; ++n) {
            CardRoute calldata c = input.cards[n];
            calls.cards[n] = abi.encodeCall(IZoneEndpoint.register, (c.route, _terms(c), c.version));
        }
    }

    /// @dev Registers and verifies the routes as the operator, then undoes it. Only the route IDs remain, in `out`.
    function _try(Input calldata input, Output memory out, Registrations memory calls) private {
        uint256 state = vm.snapshotState();
        vm.startPrank(input.operator);
        _register(out, calls);
        vm.stopPrank();
        _verify(input, out);
        if (!vm.revertToStateAndDelete(state)) revert BindingFailed();
    }

    function _register(Output memory out, Registrations memory calls) private {
        out.earnRoutes = _submit(address(out.earn), calls.earn);
        out.cardRoutes = _submit(address(out.cards), calls.cards);
    }

    function _submit(address endpoint, bytes[] memory calls) private returns (bytes32[] memory ids) {
        ids = new bytes32[](calls.length);
        for (uint256 n; n < calls.length; ++n) {
            (bool ok, bytes memory result) = endpoint.call(calls[n]);
            if (!ok) {
                assembly ("memory-safe") {
                    revert(add(result, 0x20), mload(result))
                }
            }
            ids[n] = abi.decode(result, (bytes32));
        }
    }

    function _verify(Input calldata input, Output memory out) private view {
        _checkOperator(out.earn, input.operator);
        if (out.earnRoutes.length != input.earn.length || out.cardRoutes.length != input.cards.length) {
            revert BindingFailed();
        }
        for (uint256 n; n < input.earn.length; ++n) {
            EarnRoute calldata e = input.earn[n];
            bool deposit = e.route.output == e.vault.earnShare();
            bytes32 id = out.earnRoutes[n];
            _checkRoute(out.earn, id, e.route, _terms(e), e.version);
            EarnEndpoint.Position memory p = EarnEndpoint.Position(_vault(e.vault), e.pool, deposit);
            _checkResolved(out.earn, id, abi.encode(p), abi.encode(out.earn.position(id)));
            _checkShare(out.earn, id, e.vault, deposit ? e.route.output : e.route.input);
        }
        if (address(input.spenderFactory) == address(0)) {
            if (address(out.cards) != address(0)) revert BindingFailed();
            return;
        }
        _checkOperator(out.cards, input.operator);
        if (out.cards.factory() != input.spenderFactory) revert BindingFailed();
        for (uint256 n; n < input.cards.length; ++n) {
            CardRoute calldata c = input.cards[n];
            bytes32 id = out.cardRoutes[n];
            _checkRoute(out.cards, id, c.route, _terms(c), c.version);
            _checkResolved(out.cards, id, abi.encode(_program(c)), abi.encode(out.cards.program(id)));
            _checkShare(out.cards, id, c.vault, c.route.input);
            _checkSettles(out.cards, id, c);
        }
    }

    function _checkOperator(ZoneEndpoint endpoint, address expected) private view {
        address operator = endpoint.operator();
        address pending = endpoint.pendingOperator();
        if (operator != expected || pending != address(0)) {
            revert OperatorMismatch(address(endpoint), operator, pending);
        }
    }

    /// @dev The ID also commits to the version, which the endpoint does not store.
    function _checkRoute(
        ZoneEndpoint endpoint,
        bytes32 id,
        Route calldata expected,
        bytes memory terms,
        bytes32 version
    ) private view {
        if (
            id != keccak256(abi.encode(block.chainid, endpoint, expected, keccak256(terms), version))
                || keccak256(abi.encode(endpoint.route(id))) != keccak256(abi.encode(expected))
                || keccak256(endpoint.terms(id)) != keccak256(terms) || endpoint.disabled(id)
        ) revert RouteMismatch(address(endpoint), id);
    }

    /// @dev What the terms resolved to at registration, such as the vault's asset and a card's settlement token,
    ///      still equals what they resolve to now. Callbacks recheck these, so a difference means they fail.
    function _checkResolved(ZoneEndpoint endpoint, bytes32 id, bytes memory live, bytes memory registered)
        private
        pure
    {
        if (keccak256(live) != keccak256(registered)) revert RouteMismatch(address(endpoint), id);
    }

    /// @dev Every vault callback compares the vault's share with the route's, which the binding does not hold.
    function _checkShare(ZoneEndpoint endpoint, bytes32 id, IEarnVault vault, address share) private view {
        if (address(vault) != address(0) && vault.earnShare() != share) revert RouteMismatch(address(endpoint), id);
    }

    /// @dev What the card endpoint rereads on every callback beyond the values the route pins, and Bridge's TS
    ///      handler, which the clone pays through. The factory's own error says why it names none.
    function _checkSettles(BridgeCardEndpoint endpoint, bytes32 id, CardRoute calldata c) private view {
        IBridgeSpenderFactory factory = endpoint.factory();
        address clone = endpoint.cloneOf(c.programId);
        if (
            factory.paused() || factory.getSpenderAddress(c.programId) != clone
                || !factory.isAuthorizedDestination(c.programId, c.destination)
        ) revert NotSettling(address(endpoint), id);
        factory.getSpenderHandlerWithCheckedPermissions("TS", clone);
        address vault = address(c.vault);
        if (vault == address(0)) return;
        (bool ok, bytes memory data) =
            clone.staticcall(abi.encodeCall(IBridgeSpenderClone.publicGetCall, (abi.encodePacked("TSGV", vault))));
        if (!ok || !abi.decode(abi.decode(data, (bytes)), (bool))) revert NotSettling(address(endpoint), id);
    }

    function _checkSetup(Input calldata input, Output memory out) private view {
        for (uint256 n; n < input.earn.length; ++n) {
            EarnRoute calldata e = input.earn[n];
            _checkSetup(address(out.earn), out.earnRoutes[n], e.route, e.vault, e.pool, address(0));
        }
        for (uint256 n; n < input.cards.length; ++n) {
            CardRoute calldata c = input.cards[n];
            // A converted card pays the clone the pool's token, so only a direct share-funded one hands it shares.
            bool shares = address(c.vault) != address(0) && address(c.pool) == address(0);
            address clone = shares ? out.cards.cloneOf(c.programId) : address(0);
            _checkSetup(address(out.cards), out.cardRoutes[n], c.route, c.vault, c.pool, clone);
        }
    }

    /// @dev docs/endpoints/design.md#before-the-script lists each item with the call that grants it.
    /// @param clone The program's clone, for a card the shares pay directly. Zero otherwise.
    function _checkSetup(
        address endpoint,
        bytes32 id,
        Route calldata r,
        IEarnVault vault,
        IPropAMMVenue pool,
        address clone
    ) private view {
        IPortalSetup portal = IPortalSetup(r.portal);
        _ready(portal.isIdentityEnforced(), endpoint, id, "identity", r.portal);
        _ready(portal.isTokenEnabled(r.input) && portal.areDepositsActive(r.input), endpoint, id, "token", r.input);
        _ready(portal.isTokenEnabled(r.output) && portal.areDepositsActive(r.output), endpoint, id, "token", r.output);
        bool access = portal.isAccessEnforced();
        if (!portal.isGatewayOpen()) {
            _ready(portal.hasRole(endpoint, Role.CallbackGateway), endpoint, id, "gateway role", endpoint);
        } else if (access) {
            _ready(portal.hasRole(endpoint, Role.Account), endpoint, id, "account role", endpoint);
        }
        if (access) _ready(portal.hasRole(r.recovery, Role.Account), endpoint, id, "account role", r.recovery);
        if (address(pool) != address(0)) {
            _ready(
                pool.takerAllowed(endpoint) && pool.recipientAllowed(endpoint)
                    && pool.resolveRecipient(endpoint) == endpoint,
                endpoint,
                id,
                "pool admission",
                address(pool)
            );
        }
        if (address(vault) != address(0)) {
            address[6] memory holders = [endpoint, r.recovery, address(vault), r.portal, ZONE_MESSENGER_ADDRESS, clone];
            for (uint256 n; n < holders.length; ++n) {
                if (holders[n] != address(0)) _authorized(vault.earnShare(), holders[n], endpoint, id, "share policy");
            }
        }
        if (portal.calculateDepositFee() != 0) _authorized(r.output, portal.admin(), endpoint, id, "fee recipient");
    }

    function _authorized(address token, address account, address endpoint, bytes32 id, string memory item)
        private
        view
    {
        uint64 policy = ITIP20(token).transferPolicyId();
        _ready(StdPrecompiles.TIP403_REGISTRY.isAuthorized(policy, account), endpoint, id, item, account);
    }

    function _ready(bool ok, address endpoint, bytes32 id, string memory item, address subject) private pure {
        if (!ok) revert NotReady(endpoint, id, item, subject);
    }

    function _vault(IEarnVault vault) private view returns (VaultEndpoint.Vault memory v) {
        if (address(vault) != address(0)) v = VaultEndpoint.Vault(vault, vault.asset());
    }

    /// @dev The settlement token is the input, the vault's asset or, with a pool, the pool's other token.
    function _program(CardRoute calldata c) private view returns (BridgeCardEndpoint.Program memory p) {
        p.spenderId = c.programId;
        p.destination = c.destination;
        p.vault = _vault(c.vault);
        p.pool = c.pool;
        if (address(c.vault) == address(0)) {
            p.token = c.route.input;
        } else if (address(c.pool) == address(0)) {
            p.token = p.vault.asset;
        } else {
            address base = c.pool.baseToken();
            p.token = base == p.vault.asset ? c.pool.quoteToken() : base;
        }
    }

    function _terms(EarnRoute calldata e) private pure returns (bytes memory) {
        return abi.encode(EarnTerms(address(e.vault), address(e.pool)));
    }

    function _terms(CardRoute calldata c) private pure returns (bytes memory) {
        return abi.encode(CardTerms(c.programId, c.destination, address(c.vault), address(c.pool)));
    }

    function _log(Output memory out, Registrations memory pending) private pure {
        console2.log("ZONE_EARN_ENDPOINT_ADDRESS", address(out.earn));
        _logCalls(address(out.earn), pending.earn);
        if (address(out.cards) == address(0)) return;
        console2.log("ZONE_CARD_ENDPOINT_ADDRESS", address(out.cards));
        _logCalls(address(out.cards), pending.cards);
    }

    function _logCalls(address endpoint, bytes[] memory calls) private pure {
        for (uint256 n; n < calls.length; ++n) {
            console2.log("operator call to", endpoint);
            console2.logBytes(calls[n]);
        }
    }

    /// @dev The registration keys hold calldata for the endpoint beside them, and exist only while the operator
    ///      has calls to submit. The card keys exist only with a card endpoint.
    function _write(Output memory out, Registrations memory pending, string calldata path) private {
        string memory key = "zone-endpoints";
        if (address(out.cards) != address(0)) {
            vm.serializeAddress(key, "zoneCardEndpoint", address(out.cards));
            vm.serializeBytes32(key, "zoneCardEndpointRoutes", out.cardRoutes);
            if (pending.cards.length != 0) {
                vm.serializeBytes(key, "zoneCardEndpointRegistrations", pending.cards);
            }
        }
        if (pending.earn.length != 0) vm.serializeBytes(key, "zoneEarnEndpointRegistrations", pending.earn);
        vm.serializeBytes32(key, "zoneEarnEndpointRoutes", out.earnRoutes);
        vm.writeJson(vm.serializeAddress(key, "zoneEarnEndpoint", address(out.earn)), path, ".latestOutputs");
    }

    function _deployerKey() internal view virtual returns (uint256) {
        return vm.envUint("DEPLOYER_PRIVATE_KEY");
    }

    /// @dev Not on `--resume`: the deployer's nonce may have moved, and then the addresses here are not the ones
    ///      being resumed.
    function _broadcasting() internal view virtual returns (bool) {
        return vm.isContext(VmSafe.ForgeContext.ScriptBroadcast);
    }
}
