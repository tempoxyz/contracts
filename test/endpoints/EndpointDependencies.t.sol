// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

import { ISpenderHandler } from "bridge-spender/src/ISpenderHandler.sol";
import { SpenderFactory } from "bridge-spender/src/SpenderFactory.sol";
import { IFactory } from "bridge-spender/src/lib/IFactory.sol";
import { ITIP20 } from "tempo-std/interfaces/ITIP20.sol";

import { Simple4626Vault } from "../../src/demo/Simple4626Vault.sol";
import { EarnFactory } from "../../src/earn/core/EarnFactory.sol";
import { EarnFees } from "../../src/earn/core/EarnFees.sol";
import { EarnVault } from "../../src/earn/core/EarnVault.sol";
import { ERC4626Engine, IERC4626Vault } from "../../src/earn/engines/erc4626/ERC4626Engine.sol";
import { UpshiftEngine } from "../../src/earn/engines/upshift/UpshiftEngine.sol";
import { FeeConfig } from "../../src/interfaces/earn/EarnFeeTypes.sol";
import {
    DistributorConfig,
    EarnVaultControls,
    EngineMigrationMode
} from "../../src/interfaces/earn/EarnVaultTypes.sol";
import { IEarnEngineExactWithdraw } from "../../src/interfaces/earn/engines/IEarnEngineExactWithdraw.sol";
import { IEarnEngineRedeem } from "../../src/interfaces/earn/engines/IEarnEngineRedeem.sol";
import { IEarnVault } from "../../src/interfaces/earn/IEarnVault.sol";
import { IPropAMMVenue } from "../../src/interfaces/external/propamm/IPropAMMVenue.sol";
import { CardTerms, EarnTerms, Instruction, Route } from "../../src/interfaces/endpoints/IZoneEndpoint.sol";
import { SpenderTempoSpend } from "../../src/spend/providers/bridge/SpenderTempoSpend.sol";
import { ZoneEndpoint } from "../../src/endpoints/ZoneEndpoint.sol";
import { MockUpshiftShareToken, MockUpshiftVault } from "../earn/helpers/UpshiftEngineMocks.sol";
import { DirectPoolFixture, IDirectPoolAdmin, ParOracle } from "./DirectPoolFixture.sol";

/// @dev Fills at par, then calls back the test, which plays a dependency owner acting during the fill.
contract CallbackPool {
    address public immutable baseToken;
    address public immutable quoteToken;
    address public immutable oracle = address(this);
    uint8 public constant decimals = 8;
    EndpointDependenciesTest private immutable _test;

    constructor(address base, address quote) {
        (baseToken, quoteToken, _test) = (base, quote, EndpointDependenciesTest(msg.sender));
    }

    function swapExactInput(
        bool sell,
        uint256 amount,
        uint256,
        address to,
        bytes32,
        bytes32,
        uint256,
        uint256,
        uint256,
        uint256
    ) external returns (uint256) {
        require(ITIP20(sell ? baseToken : quoteToken).transferFrom(msg.sender, address(this), amount));
        require(ITIP20(sell ? quoteToken : baseToken).transfer(to, amount));
        _test.duringFill();
        return amount;
    }
}

/// @dev Routes pin the vault and pool, and the program by its ID. The vault's engine, the pool's oracle, Bridge's
///      handler and its clone implementation are their owners' to replace, through the real owner calls here.
///      The route keeps its ID and settles on the replacement.
contract EndpointDependenciesTest is DirectPoolFixture {
    function test_routesSettleAfterAnEngineMigration() public {
        IPropAMMVenue pool = _directPool();
        bytes32 convertedCard = _convertedProgram(pool, 0);
        bytes memory position = abi.encode(earn.position(entry));
        _migrateEngine();

        // The same terms are the same route, so they cannot be registered again.
        vm.expectRevert(ZoneEndpoint.InvalidRoute.selector);
        _position(first, true, 0);
        assertEq(abi.encode(earn.position(entry)), position);
        _settles(address(earn), address(usd), _instruction(entry, 0));
        _settles(address(earn), address(earnShare), _instruction(exit, 0));
        _pays(address(usd), _instruction(shares, PAYMENT), "vault");
        _pays(address(unit), _instruction(convertedCard, PAYMENT), "converted");
    }

    /// @dev Registration asks the engine once. Later the vault refuses what its engine cannot do.
    function test_aLaterEngineWithoutExactWithdrawalBouncesOnlyShareFundedCards() public {
        ERC4626Engine replacement = _nextEngine();
        vm.mockCall(
            address(replacement),
            abi.encodeCall(replacement.supportsInterface, (type(IEarnEngineExactWithdraw).interfaceId)),
            abi.encode(false)
        );
        _swapEngine(address(replacement));
        vm.expectRevert(
            abi.encodeWithSelector(
                EarnVault.EngineCapabilityUnsupported.selector, type(IEarnEngineExactWithdraw).interfaceId
            )
        );
        earnVault.previewWithdraw(PAYMENT);
        Instruction memory ins = _instruction(shares, PAYMENT);
        uint256 held = earnShare.balanceOf(address(first));
        _rejected();
        _deliver(first, address(cards), address(earnShare), AMOUNT, ins);
        assertEq(earnShare.balanceOf(address(first)), held);
        assertFalse(cards.isSettled(shares, REF));
        _settles(address(earn), address(usd), _instruction(entry, 0));
        _settles(address(earn), address(earnShare), _instruction(exit, 0));
        // An engine that can brings the same route back.
        _migrateEngine();
        _pays(address(usd), ins, REF);
    }

    function test_convertedRoutesSettleAfterAnOracleReplacement() public {
        IDirectPoolAdmin pool = _directPool();
        bytes32 deposit = _convertedPosition(pool, true, 0);
        bytes32 redeem = _convertedPosition(pool, false, 0);
        bytes32 card = _convertedProgram(pool, 0);
        address previous = pool.oracle();
        // The pool takes a new oracle only while paused.
        pool.pause();
        pool.setOracle(address(new ParOracle()));
        pool.unpause();
        assertNotEq(pool.oracle(), previous);

        vm.expectRevert(ZoneEndpoint.InvalidRoute.selector);
        _convertedPosition(pool, true, 0);
        _settles(address(earn), address(unit), _instruction(deposit, 0));
        _settles(address(earn), address(earnShare), _instruction(redeem, 0));
        _pays(address(unit), _instruction(card, PAYMENT), "converted");
    }

    function test_cardRoutesSettleAfterAHandlerReplacement() public {
        bytes32 convertedCard = _convertedProgram(_directPool(), 0);
        address previous = _handler();
        _swapHandler(address(new SpenderTempoSpend(IFactory(address(bridgeFactory)))));
        assertNotEq(_handler(), previous);
        _checkCardsStillSettle(convertedCard);
    }

    function test_cardRoutesSettleAfterACloneImplementationUpgrade() public {
        bytes32 convertedCard = _convertedProgram(_directPool(), 0);
        address previous = bridgeFactory.implementation();
        address next = address(new SpenderFactory());
        vm.prank(bridgeAdmin);
        bridgeFactory.upgradeToAndCall(next, abi.encodeCall(SpenderFactory.initializeV2, ()));
        assertNotEq(bridgeFactory.implementation(), previous);
        _checkCardsStillSettle(convertedCard);
    }

    function _checkCardsStillSettle(bytes32 convertedCard) private {
        vm.expectRevert(ZoneEndpoint.InvalidRoute.selector);
        _program(first, false, 0);
        _pays(address(usd), _instruction(stable, PAYMENT), "stable");
        _pays(address(usd), _instruction(shares, PAYMENT), "vault");
        _pays(address(unit), _instruction(convertedCard, PAYMENT), "converted");
    }

    /// @dev The program admits this vault and it redeems, but a card payment needs an exact withdrawal.
    function test_shareFundedCardsNeedAnEngineThatWithdrawsExactly() public {
        (IEarnVault vault, address share) = _upshiftVault();
        _bridgeGovernorCall(abi.encodePacked("TSUV", uint8(1), address(vault)));
        IPropAMMVenue pool = _directPool();
        Route memory r = _route(first, share, share);
        vm.expectRevert(ZoneEndpoint.InvalidRoute.selector);
        cards.register(r, abi.encode(CardTerms(SPENDER_ID, settlement, address(vault), address(0))), 0);
        vm.expectRevert(ZoneEndpoint.InvalidRoute.selector);
        cards.register(r, abi.encode(CardTerms(SPENDER_ID, settlement, address(vault), address(pool))), 0);
        // Earn only deposits and redeems, so the same vault works there.
        r.output = address(usd);
        assertNotEq(earn.register(r, abi.encode(EarnTerms(address(vault), address(0))), 0), 0);
    }

    /// @dev The converse: an engine that only withdraws exactly takes deposits and funds cards.
    function test_redemptionRoutesNeedAnEngineThatRedeems() public {
        bytes memory query = abi.encodeCall(engine.supportsInterface, (type(IEarnEngineRedeem).interfaceId));
        vm.mockCall(address(engine), query, abi.encode(false));
        vm.expectRevert(ZoneEndpoint.InvalidRoute.selector);
        _position(first, false, "v2");
        assertNotEq(_position(first, true, "v2"), 0);
        assertNotEq(_program(first, true, "v2"), 0);
        vm.mockCall(address(engine), query, abi.encode(true));
        assertNotEq(_position(first, false, "v2"), 0);
    }

    /// @dev A pool's fill runs other code, so what the route relies on is checked again after it.
    function test_vaultShareChangedDuringAConversionStopsTheDeposit() public {
        bytes32 id = _convertedPosition(_callbackPool(), true, 0);
        _onFill = _reportShare;
        _argument = stray;
        _stopped(address(earn), address(unit), _instruction(id, 0));
        _argument = address(earnShare);
        _settles(address(earn), address(unit), _instruction(id, 0));
    }

    function test_programRevokedDuringAConversionStopsThePayment() public {
        bytes32 id = _convertedProgram(_callbackPool(), 0);
        _onFill = _revokeDestination;
        _argument = settlement;
        _stopped(address(cards), address(earnShare), _instruction(id, PAYMENT));
        _onFill = _nothing;
        _pays(address(unit), _instruction(id, PAYMENT), "after");
    }

    function test_replacementsDuringAConversionStillSettle() public {
        IPropAMMVenue pool = _callbackPool();
        bytes32 deposit = _convertedPosition(pool, true, 0);
        bytes32 card = _convertedProgram(pool, 0);
        _onFill = _swapEngine;
        _argument = address(_nextEngine());
        _settles(address(earn), address(unit), _instruction(deposit, 0));
        assertEq(earnVault.engine(), _argument);
        _onFill = _swapHandler;
        _argument = address(new SpenderTempoSpend(IFactory(address(bridgeFactory))));
        _pays(address(unit), _instruction(card, PAYMENT), "replaced");
        assertEq(_handler(), _argument);
    }

    function _handler() private view returns (address) {
        return address(bridgeFactory.getSpenderHandlerWithCheckedPermissions(PREFIX_TEMPO_SPEND, spender));
    }

    function(address) internal _onFill = _nothing;
    address private _argument;

    function duringFill() external {
        _onFill(_argument);
    }

    function _nothing(address) private { }

    function _reportShare(address share) private {
        vm.mockCall(address(earnVault), abi.encodeCall(earnVault.earnShare, ()), abi.encode(share));
    }

    function _revokeDestination(address destination) private {
        vm.prank(bridgeGovernor);
        bridgeFactory.updateSpenderDestination(SPENDER_ID, destination, false);
    }

    function _swapEngine(address replacement) private {
        earnVault.migrateEngine(replacement, 1, earnVault.totalAssets() - 10);
    }

    function _swapHandler(address replacement) private {
        vm.prank(bridgeAdmin);
        bridgeFactory.setSpenderHandler(PREFIX_TEMPO_SPEND, ISpenderHandler(replacement));
    }

    function _callbackPool() private returns (IPropAMMVenue pool) {
        pool = IPropAMMVenue(address(new CallbackPool(address(usd), address(unit))));
        _mintUsd(address(pool), 100e6);
        unit.mint(address(pool), 100e6);
        unit.mint(address(first), 100e6);
    }

    function _nextEngine() private returns (ERC4626Engine replacement) {
        Simple4626Vault next = new Simple4626Vault(address(usd), "Next vault", "vNEXT", 6);
        replacement = new ERC4626Engine(IERC4626Vault(address(next)), address(this), "", "");
        replacement.initializeEarnVault(address(earnVault));
    }

    function _migrateEngine() private {
        ERC4626Engine replacement = _nextEngine();
        _swapEngine(address(replacement));
        assertEq(earnVault.engine(), address(replacement));
    }

    function _stopped(address endpoint, address token, Instruction memory ins) private {
        _expectReceiverError(endpoint, token, AMOUNT, _data(ins), ZoneEndpoint.InvalidRoute.selector);
        _rejected();
        _deliver(first, endpoint, token, AMOUNT, ins);
        assertFalse(ZoneEndpoint(endpoint).isSettled(ins.route, ins.ref));
    }

    function _settles(address endpoint, address token, Instruction memory ins) private {
        address output = ZoneEndpoint(endpoint).route(ins.route).output;
        uint256 before = first.credited(output, address(this));
        _deliver(first, endpoint, token, AMOUNT, ins);
        assertGt(first.credited(output, address(this)), before);
        assertTrue(ZoneEndpoint(endpoint).isSettled(ins.route, ins.ref));
        _assertEmpty(endpoint);
    }

    /// @dev Card references are shared by the program's routes, so each payment names its own.
    function _pays(address currency, Instruction memory ins, bytes32 ref) private {
        uint256 before = usd.balanceOf(settlement) + unit.balanceOf(settlement);
        ins.ref = ref;
        _settles(address(cards), cards.route(ins.route).input, ins);
        assertEq(usd.balanceOf(settlement) + unit.balanceOf(settlement), before + PAYMENT);
        assertEq(cards.program(ins.route).token, currency);
    }

    function _upshiftVault() private returns (IEarnVault, address share) {
        MockUpshiftShareToken receipt = new MockUpshiftShareToken("Upshift USD", "upUSD", 6);
        MockUpshiftVault upshift = new MockUpshiftVault(address(usd), address(receipt));
        receipt.setVault(address(upshift));
        UpshiftEngine redeemOnly = new UpshiftEngine(upshift, address(this), 2 days, "Upshift USD", "upUSD");
        EarnFactory factory = new EarnFactory(address(tip20Factory), address(new EarnVault()), address(new EarnFees()));
        FeeConfig memory noFees;
        EarnVault vault;
        (share, vault,) = factory.deploy(
            EarnFactory.DeployParams({
                deploymentId: bytes32("redeem-only"),
                engine: address(redeemOnly),
                owner: address(this),
                controls: EarnVaultControls({
                    emergencyGuardian: address(this),
                    asyncJanitor: address(this),
                    maxManagedAssets: 0,
                    migrationMode: EngineMigrationMode.OperatorEnabled
                }),
                distributorConfig: DistributorConfig(address(0), 0),
                fees: noFees,
                transferPolicyId: 0
            })
        );
        redeemOnly.initializeEarnVault(address(vault));
        return (IEarnVault(address(vault)), share);
    }
}
