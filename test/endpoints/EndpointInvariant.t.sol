// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

import { Test } from "forge-std/Test.sol";
import { Vm } from "forge-std/Vm.sol";
import { StdPrecompiles } from "tempo-std/StdPrecompiles.sol";
import { ITIP20Token } from "tempo-std/interfaces/ITIP20.sol";

import { ZONE_MESSENGER_ADDRESS } from "../../src/interfaces/external/tempo/IZone.sol";
import { IEarnVault } from "../../src/interfaces/earn/IEarnVault.sol";
import { IPropAMMVenue } from "../../src/interfaces/external/propamm/IPropAMMVenue.sol";
import {
    CardTerms,
    EarnTerms,
    IZoneEndpoint,
    Instruction,
    Route
} from "../../src/interfaces/endpoints/IZoneEndpoint.sol";
import { BridgeCardEndpoint } from "../../src/endpoints/BridgeCardEndpoint.sol";
import { EarnEndpoint } from "../../src/endpoints/EarnEndpoint.sol";
import { ZoneEndpoint } from "../../src/endpoints/ZoneEndpoint.sol";
import { DirectPoolFixture } from "./DirectPoolFixture.sol";
import { Delivery } from "./EndpointFixture.sol";

/// @dev Everything the handler acts on. It operates both endpoints and issues the two stablecoins.
struct World {
    Delivery[2] portals;
    EarnEndpoint earn;
    BridgeCardEndpoint cards;
    ITIP20Token usd;
    ITIP20Token unit;
    ITIP20Token share;
    IEarnVault vault;
    IPropAMMVenue pool;
    address venue;
    address clone;
    address settlement;
    bytes32 programId;
    uint64 org;
}

/// @dev Random deliveries on every kind of route, two Portals and both return paths, with a model of what each may
///      change. A mismatch is kept in `fault`, since a revert here would only discard the call.
contract EndpointHandler is Test {
    enum Kind {
        Deposit,
        Redeem,
        ConvertedDeposit,
        ConvertedRedeem,
        StableCard,
        ShareCard,
        ConvertedCard
    }

    struct Lane {
        bytes32 id;
        Delivery portal;
        ZoneEndpoint endpoint;
        ITIP20Token input;
        ITIP20Token output;
        Kind kind;
        bool retired;
    }

    uint256 internal constant REFS = 48;
    uint256 internal constant MAX_LANES = 30;
    /// @dev Whom each ciphertext names. The handler itself requests every withdrawal.
    address internal constant NAMED = address(0xacc);

    World internal w;
    Lane[] internal lanes;
    string public fault;
    uint256[7] public settled;
    uint256 public bounced;
    uint256 public reused;
    uint256 public returnedToSender;
    /// @dev A reference's scope is its route, or the program for every card route.
    mapping(bytes32 scope => mapping(bytes32 ref => bool)) internal used;
    mapping(address token => uint256) public paid;
    mapping(address portal => mapping(address token => uint256)) public escrow;
    mapping(address endpoint => mapping(address token => uint256)) public donated;

    constructor(World memory world) {
        w = world;
    }

    function start() external {
        w.earn.acceptOperator();
        w.cards.acceptOperator();
        for (uint256 p; p < 2; ++p) {
            for (uint256 k; k < 7; ++k) {
                _register(w.portals[p], Kind(k));
            }
            ITIP20Token[3] memory all = tokens();
            for (uint256 t; t < all.length; ++t) {
                escrow[address(w.portals[p])][address(all[t])] = all[t].balanceOf(address(w.portals[p]));
            }
        }
    }

    // ------------------------------------------------------------------
    // Actions
    // ------------------------------------------------------------------

    function deliver(uint256 laneSeed, uint256 refSeed, uint256 amount, uint256 payment, uint256 minNet, uint256 feeCap)
        external
    {
        Lane memory lane = lanes[laneSeed % lanes.length];
        amount = bound(amount, 1, 101e6);
        Instruction memory ins;
        ins.route = lane.id;
        ins.ref = bytes32(1 + refSeed % REFS);
        ins.expiry = uint64(block.timestamp);
        ins.minNet = uint128(bound(minNet, 0, amount / 4));
        ins.feeCap = uint128(bound(feeCap, 0, 60_000));
        if (_isCard(lane.kind)) ins.payment = uint128(bound(payment, 0, amount));
        ins.encrypted.ciphertext = abi.encode(NAMED, bytes32(0));

        Before memory b = _before(lane);
        bool blocked = _mustBounce(lane, ins);
        bool fits = !blocked && _fits(lane, ins, amount);
        vm.recordLogs();
        // forge-lint: disable-next-line(unsafe-typecast)
        try lane.portal.relay(address(lane.endpoint), address(lane.input), uint128(amount), w.org, 0, abi.encode(ins)) {
            if (blocked) _fail("settled against its terms");
            _checkSettled(lane, ins, amount, b);
        } catch {
            ++bounced;
            if (used[_scope(lane)][ins.ref]) ++reused;
            if (fits) _fail("a valid delivery bounced");
            Before memory a = _before(lane);
            if (keccak256(abi.encode(a)) != keccak256(abi.encode(b))) _fail("a bounce moved value");
        }
        // An unregistered card ID has no program, so it reads false; the program's references stay used.
        bool expected = used[_scope(lane)][ins.ref] && !(lane.retired && _isCard(lane.kind));
        if (lane.endpoint.isSettled(lane.id, ins.ref) != expected) _fail("reference state");
    }

    /// @dev Unregisters a route and registers a replacement beside it, as an upgrade would.
    function unregister(uint256 laneSeed) external {
        if (lanes.length == MAX_LANES) return;
        Lane storage lane = lanes[laneSeed % lanes.length];
        if (lane.retired) return;
        lane.endpoint.unregister(lane.id);
        lane.retired = true;
        _register(lane.portal, lane.kind);
    }

    /// @dev Anyone can try to send tokens. The closed policy keeps them out.
    function donate(uint256 seed, uint256 amount) external {
        (address endpoint, ITIP20Token token) = _target(seed);
        if (token == w.share) return;
        amount = bound(amount, 1, 10e6);
        token.mint(address(this), amount);
        token.transfer(endpoint, amount);
        if (token.balanceOf(endpoint) != donated[endpoint][address(token)]) _fail("accepted a direct transfer");
    }

    /// @dev Anyone may seed one unit of a token an endpoint holds none of. It neither funds nor blocks a delivery.
    function seed(uint256 seed_) external {
        (address endpoint, ITIP20Token token) = _target(seed_);
        if (token == w.share) {
            vm.prank(address(w.portals[0]));
            token.transfer(address(this), 1);
            escrow[address(w.portals[0])][address(token)] -= 1;
        } else {
            token.mint(address(this), 1);
        }
        token.approve(endpoint, 1);
        bool empty = token.balanceOf(endpoint) == 0;
        try IZoneEndpoint(endpoint).seed(address(token)) {
            if (!empty) _fail("seeded a token it already held");
            donated[endpoint][address(token)] += 1;
        } catch {
            if (empty) _fail("refused a seed");
            token.approve(endpoint, 0);
        }
    }

    /// @dev Balances that did get in, as through the Messenger, must neither fund nor block a later delivery.
    function strand(uint256 seed, uint256 amount) external {
        (address endpoint, ITIP20Token token) = _target(seed);
        if (token == w.share) return;
        amount = bound(amount, 1, 10e6);
        token.mint(ZONE_MESSENGER_ADDRESS, amount);
        vm.prank(ZONE_MESSENGER_ADDRESS);
        token.transfer(endpoint, amount);
        donated[endpoint][address(token)] += amount;
    }

    function setFees(uint256 portalSeed, uint256 deposit, uint256 bounceback) external {
        w.portals[portalSeed % 2].setFees(uint128(bound(deposit, 0, 50_000)), uint128(bound(bounceback, 0, 5_000)));
    }

    function activateReturns(uint256 seed) external {
        Delivery portal = w.portals[seed % 2];
        ZoneEndpoint endpoint = seed / 2 % 2 == 0 ? ZoneEndpoint(w.earn) : ZoneEndpoint(w.cards);
        bool active = endpoint.returnsActive(address(portal));
        if (!portal.supportsReturns()) {
            try endpoint.activateReturns(address(portal)) {
                _fail("activated without returnToZone");
            } catch { }
            portal.setSupportsReturns();
        }
        try endpoint.activateReturns(address(portal)) {
            if (active) _fail("activated twice");
        } catch {
            if (!active) _fail("activation refused");
        }
    }

    function accrue(uint256 bps) external {
        w.usd.mint(w.venue, w.usd.balanceOf(w.venue) * bound(bps, 1, 100) / 10_000);
    }

    // ------------------------------------------------------------------
    // Model
    // ------------------------------------------------------------------

    struct Before {
        uint256 input;
        uint256 output;
        uint256 paidUsd;
        uint256 paidUnit;
        uint256 supply;
        uint256 creditNamed;
        uint256 creditSender;
        uint256 deposits;
    }

    function _before(Lane memory lane) private view returns (Before memory b) {
        b.input = lane.input.balanceOf(address(lane.portal));
        b.output = lane.output.balanceOf(address(lane.portal));
        b.paidUsd = w.usd.balanceOf(w.settlement);
        b.paidUnit = w.unit.balanceOf(w.settlement);
        b.supply = w.share.totalSupply();
        b.creditNamed = lane.portal.credited(address(lane.output), NAMED);
        b.creditSender = lane.portal.credited(address(lane.output), address(this));
        b.deposits = lane.portal.deposits();
    }

    /// @dev Terms that never settle, whatever the vault or pool does.
    function _mustBounce(Lane memory lane, Instruction memory ins) private view returns (bool) {
        return lane.retired || used[_scope(lane)][ins.ref] || ins.minNet == 0
            || lane.portal.calculateDepositFee() > ins.feeCap || (_isCard(lane.kind) && ins.payment == 0);
    }

    /// @dev Terms that always settle when the Portal and the pool hold enough, whatever the endpoint already holds.
    ///      The endpoint, the vault and the pool take no fee, so only the Portal's fees come out of the return.
    function _fits(Lane memory lane, Instruction memory ins, uint256 amount) private view returns (bool) {
        if (amount > lane.input.balanceOf(address(lane.portal))) return false;
        uint256 fee = lane.portal.calculateDepositFee();
        uint256 gross;
        if (_isCard(lane.kind)) {
            uint256 cost = lane.kind == Kind.StableCard ? ins.payment : w.vault.previewWithdraw(ins.payment);
            if (amount < cost + ins.minNet + ins.feeCap) return false;
            if (lane.kind == Kind.ConvertedCard && !_poolHolds(w.unit, ins.payment)) return false;
            gross = amount - cost;
        } else if (lane.kind == Kind.Deposit || lane.kind == Kind.ConvertedDeposit) {
            if (lane.kind == Kind.ConvertedDeposit && !_poolHolds(w.usd, amount)) return false;
            // The vault has no deposit preview. A deposit rounds down where a withdrawal rounds up, twice each.
            gross = w.vault.previewWithdraw(amount);
            gross -= gross < 4 ? gross : 4;
        } else {
            gross = w.vault.previewRedeem(amount);
            if (lane.kind == Kind.ConvertedRedeem && !_poolHolds(w.unit, gross)) return false;
        }
        return gross >= fee + ins.minNet && gross >= fee + lane.portal.calculateBouncebackFee();
    }

    function _poolHolds(ITIP20Token token, uint256 amount) private view returns (bool) {
        return token.balanceOf(address(w.pool)) >= amount;
    }

    function _checkSettled(Lane memory lane, Instruction memory ins, uint256 amount, Before memory b) private {
        used[_scope(lane)][ins.ref] = true;
        ++settled[uint256(lane.kind)];
        Delivery portal = lane.portal;
        uint256 net = portal.net();
        uint256 gross = net + portal.calculateDepositFee();
        // The switch alone decides who is credited: the sender, or the account the ciphertext names.
        bool toSender = lane.endpoint.returnsActive(address(portal));
        if (toSender) ++returnedToSender;
        if (portal.returned() != toSender) _fail("return path");
        if (net < ins.minNet) _fail("below the signed minimum");
        if (portal.deposits() != b.deposits + 1) _fail("not one return");
        if (portal.credited(address(lane.output), NAMED) != b.creditNamed + (toSender ? 0 : net)) _fail("credit");
        if (portal.credited(address(lane.output), address(this)) != b.creditSender + (toSender ? net : 0)) {
            _fail("sender credit");
        }
        escrow[address(portal)][address(lane.input)] -= amount;
        escrow[address(portal)][address(lane.output)] += net;

        bool unitCard = lane.kind == Kind.ConvertedCard;
        paid[address(unitCard ? w.unit : w.usd)] += ins.payment;
        if (lane.kind == Kind.StableCard && amount - gross != ins.payment) _fail("stablecoin debit");
        _checkReceipt(lane, ins, amount, gross);
    }

    function _checkReceipt(Lane memory lane, Instruction memory ins, uint256 amount, uint256 gross) private {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 receipts;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] != IZoneEndpoint.Settled.selector) continue;
            ++receipts;
            if (
                logs[i].emitter != address(lane.endpoint) || logs[i].topics[1] != lane.id
                    || logs[i].topics[2] != ins.ref || keccak256(logs[i].data) != keccak256(abi.encode(amount, gross))
            ) _fail("receipt");
        }
        if (receipts != 1) _fail("receipt count");
    }

    function _scope(Lane memory lane) private view returns (bytes32) {
        return _isCard(lane.kind) ? w.programId : lane.id;
    }

    function _isCard(Kind kind) private pure returns (bool) {
        return kind >= Kind.StableCard;
    }

    function _fail(string memory reason) private {
        if (bytes(fault).length == 0) fault = reason;
    }

    // ------------------------------------------------------------------
    // Setup and views
    // ------------------------------------------------------------------

    function _register(Delivery portal, Kind kind) private {
        bool converted = kind == Kind.ConvertedDeposit || kind == Kind.ConvertedRedeem;
        bool deposit = kind == Kind.Deposit || kind == Kind.ConvertedDeposit;
        Lane memory lane;
        lane.portal = portal;
        lane.kind = kind;
        lane.endpoint = _isCard(kind) ? ZoneEndpoint(w.cards) : ZoneEndpoint(w.earn);
        ITIP20Token cash = converted ? w.unit : w.usd;
        lane.input = deposit ? cash : w.share;
        lane.output = deposit ? w.share : cash;
        if (_isCard(kind)) lane.input = lane.output = kind == Kind.StableCard ? w.usd : w.share;
        // Each lane has its own recovery account, so a replacement is another route beside the one it replaces.
        address recovery = address(uint160(0xb0b0b0 + lanes.length));
        Route memory r = Route(address(portal), w.org, address(lane.input), address(lane.output), recovery);
        IPropAMMVenue pool = converted || kind == Kind.ConvertedCard ? w.pool : IPropAMMVenue(address(0));
        if (_isCard(kind)) {
            IEarnVault vault = kind == Kind.StableCard ? IEarnVault(address(0)) : w.vault;
            lane.id =
                w.cards.register(r, abi.encode(CardTerms(w.programId, w.settlement, address(vault), address(pool))));
        } else {
            lane.id = w.earn.register(r, abi.encode(EarnTerms(address(w.vault), address(pool))));
        }
        lanes.push(lane);
    }

    function _target(uint256 seed) private view returns (address endpoint, ITIP20Token token) {
        endpoint = seed % 2 == 0 ? address(w.earn) : address(w.cards);
        token = tokens()[seed / 2 % 3];
    }

    function tokens() public view returns (ITIP20Token[3] memory) {
        return [w.usd, w.unit, w.share];
    }

    function endpoints() public view returns (address[2] memory) {
        return [address(w.earn), address(w.cards)];
    }
}

/// @dev What stays true of both endpoints whatever is delivered, refused, retired, donated or switched over.
contract EndpointInvariantTest is DirectPoolFixture {
    EndpointHandler internal handler;
    IPropAMMVenue internal pool;

    function setUp() public override {
        super.setUp();
        pool = _directPool();
        unit.mint(address(second), 1_000e6);
        handler = new EndpointHandler(
            World({
                portals: [first, second],
                earn: earn,
                cards: cards,
                usd: usd,
                unit: unit,
                share: earnShare,
                vault: IEarnVault(address(earnVault)),
                pool: pool,
                venue: address(venue),
                clone: spender,
                settlement: settlement,
                programId: SPENDER_ID,
                org: ORG
            })
        );
        usd.grantRole(ISSUER_ROLE, address(handler));
        unit.grantRole(ISSUER_ROLE, address(handler));
        earn.transferOperator(address(handler));
        cards.transferOperator(address(handler));
        handler.start();

        bytes4[] memory selectors = new bytes4[](11);
        // Four calls in ten are deliveries.
        for (uint256 i; i < 4; ++i) {
            selectors[i] = EndpointHandler.deliver.selector;
        }
        selectors[4] = EndpointHandler.unregister.selector;
        selectors[5] = EndpointHandler.donate.selector;
        selectors[6] = EndpointHandler.strand.selector;
        selectors[7] = EndpointHandler.setFees.selector;
        selectors[8] = EndpointHandler.activateReturns.selector;
        selectors[9] = EndpointHandler.accrue.selector;
        selectors[10] = EndpointHandler.seed.selector;
        targetContract(address(handler));
        targetSelector(FuzzSelector({ addr: address(handler), selectors: selectors }));
    }

    /// @dev Outcomes match the model: one receipt per use of a reference, exact debits and no value moved by a bounce.
    function invariant_deliveriesMatchTheModel() public view {
        assertEq(handler.fault(), "");
    }

    /// @dev An endpoint holds only what the Messenger stranded and the seeds, and at most one standing unit of
    ///      allowance per spender.
    function invariant_endpointsKeepOnlyWhatWasSentAndStandingUnits() public view {
        address[2] memory endpoints = handler.endpoints();
        ITIP20Token[3] memory tokens = handler.tokens();
        address[5] memory spenders = [address(earnVault), address(pool), spender, address(first), address(second)];
        for (uint256 e; e < endpoints.length; ++e) {
            for (uint256 t; t < tokens.length; ++t) {
                assertEq(tokens[t].balanceOf(endpoints[e]), handler.donated(endpoints[e], address(tokens[t])));
                for (uint256 s; s < spenders.length; ++s) {
                    assertLe(tokens[t].allowance(endpoints[e], spenders[s]), 1);
                }
            }
        }
    }

    function invariant_paymentsAndEscrowMatchTheReceipts() public view {
        assertEq(usd.balanceOf(settlement), handler.paid(address(usd)));
        assertEq(unit.balanceOf(settlement), handler.paid(address(unit)));
        ITIP20Token[3] memory tokens = handler.tokens();
        for (uint256 t; t < tokens.length; ++t) {
            address token = address(tokens[t]);
            assertEq(tokens[t].balanceOf(address(first)), handler.escrow(address(first), token));
            assertEq(tokens[t].balanceOf(address(second)), handler.escrow(address(second), token));
        }
    }

    function invariant_onlyTheMessengerIsAdmittedAtRest() public view {
        address[2] memory endpoints = handler.endpoints();
        for (uint256 e; e < endpoints.length; ++e) {
            (bool admitted,) =
                StdPrecompiles.TIP403_REGISTRY.validateReceivePolicy(address(usd), ZONE_MESSENGER_ADDRESS, endpoints[e]);
            assertTrue(admitted);
            (admitted,) =
                StdPrecompiles.TIP403_REGISTRY.validateReceivePolicy(address(usd), address(handler), endpoints[e]);
            assertFalse(admitted);
        }
    }

    /// @dev The invariants say something only if the handler reaches every flow, a reuse and both return paths.
    function test_handlerReachesEveryOutcome() public {
        for (uint256 i; i < 400; ++i) {
            uint256[6] memory seed;
            for (uint256 j; j < 6; ++j) {
                seed[j] = uint256(keccak256(abi.encode(i, j)));
            }
            handler.deliver(seed[0], seed[1], seed[2], seed[3], seed[4], seed[5]);
            if (i % 50 == 0) handler.unregister(seed[0]);
            if (i % 40 == 0) handler.setFees(seed[0], seed[1], seed[2]);
            if (i % 30 == 0) handler.strand(seed[0], seed[1]);
            if (i % 20 == 0) handler.donate(seed[0], seed[1]);
            if (i % 60 == 0) handler.accrue(seed[0]);
            if (i % 15 == 0) handler.seed(seed[0]);
            if (i > 200 && i % 25 == 0) handler.activateReturns(seed[0]);
        }
        for (uint256 kind; kind < 7; ++kind) {
            assertGt(handler.settled(kind), 0);
        }
        assertGt(handler.bounced(), 0);
        assertGt(handler.reused(), 0);
        assertGt(handler.returnedToSender(), 0);
        invariant_deliveriesMatchTheModel();
        invariant_endpointsKeepOnlyWhatWasSentAndStandingUnits();
        invariant_paymentsAndEscrowMatchTheReceipts();
        invariant_onlyTheMessengerIsAdmittedAtRest();
    }
}
