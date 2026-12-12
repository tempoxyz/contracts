// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

import { ITIP20 } from "tempo-std/interfaces/ITIP20.sol";
import { ZoneMessenger } from "tempo-zones/tempo/ZoneMessenger.sol";
import { IRouterPropAMMPool } from "../../../earn/helpers/EarnRouterTestBase.sol";
import { MockRecipientRegistry, PropAMMTestOracle } from "../../../earn/helpers/PropAMMEngineMocks.sol";
import { IEarnVault } from "../../../../src/interfaces/earn/IEarnVault.sol";
import { IPropAMMVenue } from "../../../../src/interfaces/external/propamm/IPropAMMVenue.sol";
import { IActionAdmission } from "../../../../src/interfaces/zone/IZoneAction.sol";
import { EarnAction } from "../../../../src/zone/actions/EarnAction.sol";
import { WithdrawalReceiver } from "../../../../src/zone/actions/WithdrawalReceiver.sol";
import { ActionFixture } from "./ActionFixture.sol";

/// @dev Consumes approvals exactly but either misreports a par conversion or ignores the redemption minimum.
contract BadVenue {
    address public immutable baseToken;
    address public immutable quoteToken;
    address public immutable earnShare;
    address public immutable oracle;

    constructor(address input, address output, address share, address feed) {
        baseToken = input;
        quoteToken = output;
        earnShare = share;
        oracle = feed;
    }

    function asset() external view returns (address) {
        return quoteToken;
    }

    function engine() external view returns (address) {
        return address(this);
    }

    function swapExactInput(
        bool,
        uint256 amount,
        uint256,
        address receiver,
        bytes32,
        bytes32,
        uint256,
        uint256,
        uint256,
        uint256
    ) external returns (uint256) {
        require(ITIP20(baseToken).transferFrom(msg.sender, address(this), amount));
        require(ITIP20(quoteToken).transfer(receiver, amount));
        return amount - 1;
    }

    function redeem(uint256 amount, address receiver, uint256 minimum) external returns (uint256) {
        require(ITIP20(earnShare).transferFrom(msg.sender, address(this), amount));
        require(ITIP20(quoteToken).transfer(receiver, minimum - 1));
        return minimum - 1;
    }
}

contract EarnActionTest is ActionFixture {
    IRouterPropAMMPool private pool;
    PropAMMTestOracle private oracle;
    EarnAction.Route private route;
    uint256 private constant PAR = 100_000_000;

    function setUp() public override {
        super.setUp();
        oracle = new PropAMMTestOracle();
        oracle.set(PAR, block.timestamp);
        pool = IRouterPropAMMPool(
            deployCode(
                "test/earn/fixtures/propamm/DirectPropAMM.json",
                abi.encode(
                    address(coin),
                    address(usd),
                    address(oracle),
                    address(new MockRecipientRegistry()),
                    address(this),
                    address(this),
                    1 days,
                    50
                )
            )
        );
        coin.mint(address(pool), 1_000e6);
        _mintUsd(address(pool), 1_000e6);
        pool.unpause();
        route = EarnAction.Route(IEarnVault(address(earnVault)), address(coin), pool, "route");
    }

    function deployEntry(EarnAction.Route memory cfg, address payout, IActionAdmission admission)
        external
        returns (EarnAction)
    {
        return new EarnAction(cfg, EarnAction.Direction.Deposit, payout, admission);
    }

    function _swapped() private returns (EarnAction buy, bytes32 grant) {
        buy = this.deployEntry(route, address(earnVault), gate);
        grant = gate.admit(address(buy), address(portal), ORG, "pool");
        pool.setRecipientAllowed(address(buy), true);
        pool.setTakerAllowed(address(buy), true);
    }

    function _buy(EarnAction buy, bytes32 grant) private {
        portal.relay(address(buy), address(coin), AMOUNT, address(earnShare), ORG, _data(grant, AMOUNT, 1));
    }

    function test_parBothDirectionsAndNoResidualApprovals() public {
        (EarnAction buy, bytes32 grant) = _swapped();
        EarnAction sell =
            new EarnAction(route, EarnAction.Direction.Redeem, address(venue), IActionAdmission(address(0)));
        pool.setRecipientAllowed(address(sell), true);
        pool.setTakerAllowed(address(sell), true);
        assertTrue(buy.baseToQuote());
        assertFalse(sell.baseToQuote());
        _buy(buy, grant);
        uint128 minted = portal.net();
        uint128 assets = uint128(earnVault.previewRedeem(minted));
        portal.relay(address(sell), address(earnShare), minted, address(coin), 0, _data(0, assets, assets - FEE));
        assertEq(portal.net(), assets - FEE);
        assertEq(coin.allowance(address(buy), address(pool)), 0);
        assertEq(usd.allowance(address(sell), address(pool)), 0);
        assertEq(usd.balanceOf(address(buy)), 0);
        assertEq(usd.balanceOf(address(sell)), 0);
    }

    function test_staleOffParAndReplacedOracleRollBack() public {
        (EarnAction buy, bytes32 grant) = _swapped();
        uint256 original = coin.balanceOf(address(portal));
        oracle.set(PAR + 1, block.timestamp);
        vm.expectRevert(ZoneMessenger.CallbackRejected.selector);
        _buy(buy, grant);
        oracle.set(PAR, block.timestamp - 2 days);
        vm.expectRevert(ZoneMessenger.CallbackRejected.selector);
        _buy(buy, grant);
        oracle.set(PAR, block.timestamp);
        vm.mockCall(address(pool), abi.encodeCall(pool.oracle, ()), abi.encode(address(this)));
        vm.expectRevert(ZoneMessenger.CallbackRejected.selector);
        _buy(buy, grant);
        assertEq(coin.balanceOf(address(portal)), original);
        assertEq(portal.head(), 0);
    }

    function test_swappedLegMustMatchThePoolAndVault() public {
        BadVenue bad = new BadVenue(address(coin), address(usd), address(earnShare), address(oracle));
        _mintUsd(address(bad), AMOUNT);
        route.pool = IPropAMMVenue(address(bad));
        EarnAction buy = this.deployEntry(route, address(earnVault), gate);
        bytes32 grant = gate.admit(address(buy), address(portal), ORG, "bad");
        vm.expectRevert(ZoneMessenger.CallbackRejected.selector);
        _buy(buy, grant);
        assertEq(coin.allowance(address(buy), address(bad)), 0);

        EarnAction.Route memory cfg =
            EarnAction.Route(IEarnVault(address(bad)), address(usd), IPropAMMVenue(address(0)), 0);
        EarnAction redeem = new EarnAction(cfg, EarnAction.Direction.Redeem, address(bad), IActionAdmission(address(0)));
        vm.expectRevert(ZoneMessenger.CallbackRejected.selector);
        portal.relay(address(redeem), address(earnShare), AMOUNT, address(usd), 0, _data(0, PAY, 1));
        assertEq(usd.balanceOf(address(bad)), AMOUNT);
    }

    function test_entryBindsAdmissionPayerPairAndUnits() public {
        address v = address(earnVault);
        vm.expectRevert(EarnAction.InvalidRoute.selector);
        this.deployEntry(route, v, IActionAdmission(address(0)));
        vm.expectRevert(EarnAction.InvalidRoute.selector);
        this.deployEntry(route, address(venue), gate);
        vm.expectRevert(WithdrawalReceiver.InvalidSource.selector);
        this.deployEntry(route, address(portal), gate);
        vm.expectRevert(WithdrawalReceiver.InvalidSource.selector);
        this.deployEntry(route, settlement, gate);
        route.privateAsset = address(earnShare);
        vm.expectRevert(EarnAction.InvalidRoute.selector);
        this.deployEntry(route, v, gate);
        route.privateAsset = address(usd);
        route.pool = IPropAMMVenue(address(0));
        vm.expectRevert(EarnAction.InvalidRoute.selector);
        this.deployEntry(route, v, gate);
        route.privateAsset = address(coin);
        vm.expectRevert(EarnAction.InvalidRoute.selector);
        this.deployEntry(route, v, gate);
        route.pool = pool;
        route.customerId = 0;
        vm.expectRevert(EarnAction.InvalidRoute.selector);
        this.deployEntry(route, v, gate);
        route.customerId = "x";
        vm.mockCall(address(pool), abi.encodeCall(pool.quoteToken, ()), abi.encode(address(coin)));
        vm.expectRevert(EarnAction.InvalidRoute.selector);
        this.deployEntry(route, v, gate);
        vm.mockCall(address(pool), abi.encodeCall(pool.baseToken, ()), abi.encode(address(earnShare)));
        vm.expectRevert(EarnAction.InvalidRoute.selector);
        this.deployEntry(route, v, gate);
    }

    function test_rejectsAnUnboundEngineOrAChangedShare() public {
        address v = address(earnVault);
        vm.mockCall(v, abi.encodeCall(earnVault.engine, ()), abi.encode(settlement));
        vm.expectRevert(EarnAction.InvalidRoute.selector);
        this.deployEntry(route, v, gate);
        vm.mockCall(v, abi.encodeCall(earnVault.engine, ()), abi.encode(address(engine)));
        vm.mockCall(v, abi.encodeCall(earnVault.earnShare, ()), abi.encode(address(usd)));
        _rejectEntry(_data(entryId, AMOUNT, 1));
        vm.expectRevert(EarnAction.InvalidRoute.selector);
        this.deployEntry(route, v, gate);
    }

    function test_engineRotationRejectsQueuedEntriesAndExits() public {
        vm.mockCall(address(earnVault), abi.encodeCall(earnVault.engine, ()), abi.encode(address(this)));
        _rejectEntry(_data(entryId, AMOUNT, 1));
        vm.expectRevert(ZoneMessenger.CallbackRejected.selector);
        portal.relay(address(exit), address(earnShare), AMOUNT, address(usd), 0, _data(0, 1, 1));
    }

    function _rejectEntry(bytes memory data) private {
        vm.expectRevert(ZoneMessenger.CallbackRejected.selector);
        portal.relay(address(entry), address(usd), AMOUNT, address(earnShare), ORG, data);
    }

    function test_strictArgumentsAndNoIssuerOnExit() public {
        _rejectEntry(abi.encodePacked(_data(entryId, 1, 1), bytes1(0)));
        _rejectEntry(_data(entryId, 0, 1));
        _rejectEntry(_data(entryId, AMOUNT + 1, 1));
        _rejectEntry(_data(entryId, AMOUNT, 0));
        vm.expectRevert(ZoneMessenger.CallbackRejected.selector);
        portal.relay(address(exit), address(earnShare), AMOUNT, address(usd), 0, _data(entryId, 1, 1));
        assertEq(portal.nonce(), 0);
    }
}
