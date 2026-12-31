// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

// Test-only mocks use simple ERC-20 calls and bounded uint128 fixtures.
// forge-lint: disable-start(erc20-unchecked-transfer,unsafe-typecast)

import { ZoneRouter } from "../../src/zone/ZoneRouter.sol";
import { ZoneRouterFactory } from "../../src/zone/ZoneRouterFactory.sol";
import { ADDRESS_REGISTRY_ADDRESS } from "../../src/interfaces/external/tempo/IAddressRegistry.sol";
import { SendSpender } from "../../src/zone/spenders/SendSpender.sol";
import { IEarnVault } from "../../src/interfaces/earn/IEarnVault.sol";
import { IEarnVaultWithdrawCallback } from "../../src/interfaces/earn/IEarnWithdrawCallback.sol";
import { IPropAMMVenue } from "../../src/interfaces/external/propamm/IPropAMMVenue.sol";
import { EarnRouterTestBase } from "../earn/helpers/EarnRouterTestBase.sol";
import { MemoMockToken } from "../earn/helpers/PropAMMEngineMocks.sol";
import { HostileEarnVault } from "../earn/router/RouterHostileMocks.sol";
import { MisbehavingParPool } from "../earn/router/SingleZoneEarnRouterCustody.t.sol";
import { ClawbackToken } from "./ZoneRouterGuards.t.sol";

/// @dev A registry that resolves every address to zero.
contract ZeroRegistry {
    function resolveRecipient(address) external pure returns (address) {
        return address(0);
    }
}

/// @dev A registry whose answer is the queried address with a bit set above it.
contract DirtyRegistry {
    function resolveRecipient(address to) external pure returns (uint256) {
        return uint256(uint160(to)) | (1 << 160);
    }
}

/// @dev A token that hands `rebated` back one unit on every transfer it sends, so a send leaves part of itself
///      behind.
contract RebateToken is MemoMockToken {
    address public rebated;

    constructor() MemoMockToken("Rebate USD", "RUSD", 6) { }

    function setRebated(address rebated_) external {
        rebated = rebated_;
    }

    function _transfer(address from, address to, uint256 value) internal override {
        super._transfer(from, to, value);
        if (from == rebated) {
            balanceOf[from] += 1;
            totalSupply += 1;
        }
    }
}

/// @dev A registry whose answer is the queried address followed by `extra` more bytes, or cut to 31 bytes.
contract OddLengthRegistry {
    bool public cut;

    function setCut(bool cut_) external {
        cut = cut_;
    }

    fallback(bytes calldata data) external returns (bytes memory answer) {
        answer = abi.encode(abi.decode(data[4:], (address)), uint256(0));
        bool shorten = cut;
        assembly ("memory-safe") {
            if shorten { mstore(answer, 31) }
        }
    }
}

/// @dev A vault that pays its asset from its own funds and, by `mode`, takes no EarnShare, calls the spender
///      back mid-withdrawal (recording what that returned) before taking its input, or reports the callback
///      withdrawal and claws the EarnShare instead of calling back.
contract ScriptedVault {
    enum Mode {
        TakeNothing,
        Reenter,
        ClawInsteadOfCallback
    }

    address public immutable earnShare;
    address public immutable asset;
    Mode public mode;
    bytes public reentryCall;
    bool public reentryOk;
    bytes public reentryResult;

    constructor(address earnShare_, address asset_) {
        earnShare = earnShare_;
        asset = asset_;
    }

    function setMode(Mode mode_) external {
        mode = mode_;
    }

    function armReentry(bytes calldata data) external {
        reentryCall = data;
    }

    function supportsInterface(bytes4 id) external view returns (bool) {
        return mode == Mode.ClawInsteadOfCallback && id == type(IEarnVaultWithdrawCallback).interfaceId;
    }

    function withdrawExact(uint256 assets, address receiver, uint256 maxEarnShares) external returns (uint256) {
        if (mode == Mode.Reenter) {
            (reentryOk, reentryResult) = msg.sender.call(reentryCall);
            MemoMockToken(earnShare).transferFrom(msg.sender, address(this), maxEarnShares);
        }
        MemoMockToken(asset).transfer(receiver, assets);
        return mode == Mode.TakeNothing ? 0 : maxEarnShares;
    }

    function withdrawExactWithCallback(uint256 assets, address receiver, uint256 maxEarnShares)
        external
        returns (uint256)
    {
        ClawbackToken(earnShare).claw(msg.sender, address(this), maxEarnShares);
        MemoMockToken(asset).transfer(receiver, assets);
        return maxEarnShares;
    }
}

/// @dev SendSpender's own checks against vaults, pools, tokens and registries that misbehave, and against
///      send data and bindings no honest caller produces.
contract SendSpenderGuardsTest is EarnRouterTestBase {
    bytes32 private constant REF = keccak256("send");

    ZoneRouterFactory internal factory;
    SendSpender internal plainSends;
    ZoneRouter internal sendRouter;
    address internal to = makeAddr("to");

    function setUp() public override {
        super.setUp();
        factory = new ZoneRouterFactory();
        plainSends = new SendSpender(address(factory), IEarnVault(address(0)), IPropAMMVenue(address(0)), bytes32(0));
        sendRouter = _routerListing(address(plainSends));
    }

    function testConstructorRequiresAPoolWithCodeAndAVaultWithBothTokens() public {
        address f = address(factory);
        MisbehavingParPool pool = new MisbehavingParPool(address(alternate), address(assetA), address(oracle));
        vm.expectRevert(SendSpender.InvalidPool.selector);
        this.deploySendSpender(f, IEarnVault(address(earnVaultA)), IPropAMMVenue(makeAddr("pool")), CUSTOMER_ID);

        HostileEarnVault vault = new HostileEarnVault(address(0), address(earnA));
        vm.expectRevert(SendSpender.InvalidVault.selector);
        this.deploySendSpender(f, IEarnVault(address(vault)), IPropAMMVenue(address(pool)), CUSTOMER_ID);
        vault.setTokens(address(assetA), address(0));
        vm.expectRevert(SendSpender.InvalidVault.selector);
        this.deploySendSpender(f, IEarnVault(address(vault)), IPropAMMVenue(address(pool)), CUSTOMER_ID);

        vault.setTokens(address(assetA), address(earnA));
        this.deploySendSpender(f, IEarnVault(address(vault)), IPropAMMVenue(address(pool)), CUSTOMER_ID);
    }

    function testRejectsZeroAddressesAndOutOfRangeAmounts() public {
        alternate.mint(address(plainSends), ONE);
        vm.expectRevert(SendSpender.ZeroAddress.selector);
        _spend(address(alternate), ONE, _sendTo(address(0), address(alternate), ONE, address(0)));
        vm.expectRevert(SendSpender.ZeroAddress.selector);
        _spend(address(alternate), ONE, _sendTo(to, address(0), ONE, address(0)));

        vm.expectRevert(SendSpender.InvalidAmount.selector);
        _spend(address(alternate), ONE, _sendTo(to, address(alternate), 0, address(0)));
        vm.expectRevert(SendSpender.InvalidAmount.selector);
        _spend(address(alternate), 0, _sendTo(to, address(alternate), ONE, address(0)));
        vm.expectRevert(SendSpender.InvalidAmount.selector);
        _spend(address(alternate), uint256(type(uint128).max) + 1, _sendTo(to, address(alternate), ONE, address(0)));

        _spend(address(alternate), ONE, _sendTo(to, address(alternate), ONE, address(0)));
        assertEq(alternate.balanceOf(to), ONE);
    }

    /// @dev `maxInput` may reach the uint128 bound: such a send goes on to measure its input.
    function testMaxInputMayReachTheUint128Bound() public {
        alternate.mint(address(plainSends), ONE);
        vm.expectRevert(SendSpender.InsufficientInput.selector);
        _spend(address(alternate), type(uint128).max, _sendTo(to, address(alternate), ONE, address(0)));
    }

    /// @dev A send naming the spender or its router is refused before the registry is asked, whatever it answers.
    function testRefusesItselfOrTheRouterBeforeAskingTheRegistry() public {
        vm.etch(ADDRESS_REGISTRY_ADDRESS, address(new ZeroRegistry()).code);
        alternate.mint(address(plainSends), ONE);
        vm.expectCall(ADDRESS_REGISTRY_ADDRESS, bytes(""), 0);
        vm.expectRevert(SendSpender.InvalidRecipient.selector);
        _spend(address(alternate), ONE, _sendTo(address(plainSends), address(alternate), ONE, address(0)));
        vm.expectRevert(SendSpender.InvalidRecipient.selector);
        _spend(address(alternate), ONE, _sendTo(address(sendRouter), address(alternate), ONE, address(0)));
    }

    /// @dev A registry word with bits above the address reverts without data, as abi.decode would.
    function testRefusesARegistryAnswerWithDirtyBits() public {
        vm.etch(ADDRESS_REGISTRY_ADDRESS, address(new DirtyRegistry()).code);
        alternate.mint(address(plainSends), ONE);
        vm.expectRevert(bytes(""));
        _spend(address(alternate), ONE, _sendTo(to, address(alternate), ONE, address(0)));
    }

    function testRefusesARecipientTheRegistryResolvesToZero() public {
        vm.etch(ADDRESS_REGISTRY_ADDRESS, address(new ZeroRegistry()).code);
        alternate.mint(address(plainSends), ONE);
        vm.expectRevert(SendSpender.ZeroAddress.selector);
        _spend(address(alternate), ONE, _sendTo(to, address(alternate), ONE, address(0)));
        assertEq(alternate.balanceOf(to), 0);
    }

    /// @dev A registry answer that is not exactly one word is no answer: the send reverts rather than guess.
    function testRefusesARegistryAnswerThatIsNotOneWord() public {
        vm.etch(ADDRESS_REGISTRY_ADDRESS, address(new OddLengthRegistry()).code);
        alternate.mint(address(plainSends), ONE);
        vm.expectRevert(SendSpender.UnresolvedRecipient.selector);
        _spend(address(alternate), ONE, _sendTo(to, address(alternate), ONE, address(0)));
        OddLengthRegistry(ADDRESS_REGISTRY_ADDRESS).setCut(true);
        vm.expectRevert(SendSpender.UnresolvedRecipient.selector);
        _spend(address(alternate), ONE, _sendTo(to, address(alternate), ONE, address(0)));
    }

    function testRejectsATokenTransferThatFailsOrReturnsFalse() public {
        ClawbackToken token = new ClawbackToken();
        token.mint(address(plainSends), ONE);
        token.setTransferMode(ClawbackToken.TransferMode.Revert);
        vm.expectRevert(SendSpender.TokenCallFailed.selector);
        _spend(address(token), ONE, _sendTo(to, address(token), ONE, address(0)));
        token.setTransferMode(ClawbackToken.TransferMode.ReturnFalse);
        vm.expectRevert(SendSpender.TokenCallFalse.selector);
        _spend(address(token), ONE, _sendTo(to, address(token), ONE, address(0)));
        token.setTransferMode(ClawbackToken.TransferMode.Normal);
        _spend(address(token), ONE, _sendTo(to, address(token), ONE, address(0)));
        assertEq(token.balanceOf(to), ONE);
    }

    /// @dev Through a vault, the output is never the input itself, and a vault backing its own EarnShare is no
    ///      vault at all.
    function testRejectsAVaultSendOfTheInputOrOfAVaultWhoseAssetIsItsShare() public {
        _publicDeposit(address(this), ONE);
        earnA.transfer(address(plainSends), ONE);
        vm.expectRevert(abi.encodeWithSelector(SendSpender.WrongInputToken.selector, address(earnA)));
        _spend(address(earnA), ONE, _sendTo(to, address(earnA), ONE, address(earnVaultA)));

        HostileEarnVault selfBacked = new HostileEarnVault(address(earnA), address(earnA));
        vm.expectRevert(abi.encodeWithSelector(SendSpender.WrongInputToken.selector, address(earnA)));
        _spend(address(earnA), ONE, _sendTo(to, address(assetA), ONE, address(selfBacked)));
    }

    /// @dev A pool that converts without taking all of the redeemed asset leaves it behind, which no spend may,
    ///      and one that pays short cannot settle.
    function testAConversionThatLeavesTheVaultAssetBehindCannotSettle() public {
        MisbehavingParPool pool = new MisbehavingParPool(address(alternate), address(assetA), address(oracle));
        alternate.mint(address(pool), POOL_INVENTORY);
        SendSpender sends = new SendSpender(
            address(factory), IEarnVault(address(earnVaultA)), IPropAMMVenue(address(pool)), CUSTOMER_ID
        );
        sendRouter = _routerListing(address(sends));
        _publicDeposit(address(this), 10 * ONE);
        uint256 maxShares = earnVaultA.previewWithdraw(3 * ONE) + 2;
        earnA.transfer(address(sends), maxShares);

        pool.setMode(MisbehavingParPool.Mode.PullShort);
        vm.prank(address(sendRouter));
        vm.expectRevert(abi.encodeWithSelector(SendSpender.ResidualBalance.selector, address(assetA)));
        sends.spendFrom(address(earnA), maxShares, _sendTo(to, address(alternate), 3 * ONE, address(earnVaultA)));

        // A conversion that pays short is caught at the pool, before the spender pays anyone.
        pool.setMode(MisbehavingParPool.Mode.PayShort);
        vm.prank(address(sendRouter));
        vm.expectRevert(SendSpender.DestinationNotPaid.selector);
        sends.spendFrom(address(earnA), maxShares, _sendTo(to, address(alternate), 3 * ONE, address(earnVaultA)));

        pool.setMode(MisbehavingParPool.Mode.Exact);
        vm.prank(address(sendRouter));
        sends.spendFrom(address(earnA), maxShares, _sendTo(to, address(alternate), 3 * ONE, address(earnVaultA)));
        assertEq(alternate.balanceOf(to), 3 * ONE);
        assertEq(assetA.balanceOf(address(sends)), 0);
    }

    /// @dev A paired stablecoin that leaves part of a send with the spender cannot settle: no spend may leave its
    ///      output behind.
    function testAConversionThatLeavesTheParStablecoinBehindCannotSettle() public {
        RebateToken par = new RebateToken();
        MisbehavingParPool pool = new MisbehavingParPool(address(par), address(assetA), address(oracle));
        par.mint(address(pool), POOL_INVENTORY);
        SendSpender sends = new SendSpender(
            address(factory), IEarnVault(address(earnVaultA)), IPropAMMVenue(address(pool)), CUSTOMER_ID
        );
        sendRouter = _routerListing(address(sends));
        par.setRebated(address(sends));
        _publicDeposit(address(this), 10 * ONE);
        uint256 maxShares = earnVaultA.previewWithdraw(3 * ONE) + 2;
        earnA.transfer(address(sends), maxShares);
        vm.prank(address(sendRouter));
        vm.expectRevert(abi.encodeWithSelector(SendSpender.ResidualBalance.selector, address(par)));
        sends.spendFrom(address(earnA), maxShares, _sendTo(to, address(par), 3 * ONE, address(earnVaultA)));
    }

    /// @dev A vault that pays from its own funds without taking any EarnShare has spent nothing of the input.
    function testAVaultThatTakesNoInputCannotSettle() public {
        ScriptedVault vault = new ScriptedVault(address(earnA), address(assetA));
        assetA.mint(address(vault), ONE);
        _publicDeposit(address(this), 2 * ONE);
        earnA.transfer(address(plainSends), 2 * ONE);
        vm.expectRevert(SendSpender.NothingSpent.selector);
        _spend(address(earnA), 2 * ONE, _sendTo(to, address(assetA), ONE, address(vault)));
    }

    /// @dev A vault that reports the callback withdrawal but takes the EarnShare some other way, as a share with
    ///      a clawback allows, never settles: only the callback may take the input.
    function testACallbackVaultThatSkipsTheCallbackCannotSettle() public {
        ClawbackToken share = new ClawbackToken();
        ScriptedVault vault = new ScriptedVault(address(share), address(assetA));
        vault.setMode(ScriptedVault.Mode.ClawInsteadOfCallback);
        assetA.mint(address(vault), ONE);
        share.mint(address(plainSends), 2 * ONE);
        vm.expectRevert(SendSpender.NothingSpent.selector);
        _spend(address(share), 2 * ONE, _sendTo(to, address(assetA), ONE, address(vault)));
    }

    /// @dev A vault calling the spender's `spendFrom` mid-withdrawal is refused by the lock, before any caller
    ///      check, and the outer send still settles.
    function testReentryIntoSpendFromIsRefused() public {
        ScriptedVault vault = new ScriptedVault(address(earnA), address(assetA));
        vault.setMode(ScriptedVault.Mode.Reenter);
        assetA.mint(address(vault), ONE);
        _publicDeposit(address(this), 2 * ONE);
        earnA.transfer(address(plainSends), 2 * ONE);
        vault.armReentry(
            abi.encodeCall(SendSpender.spendFrom, (address(earnA), ONE, _sendTo(to, address(earnA), ONE, address(0))))
        );

        _spend(address(earnA), ONE, _sendTo(to, address(assetA), ONE, address(vault)));
        assertFalse(vault.reentryOk());
        assertEq(vault.reentryResult(), abi.encodeWithSelector(SendSpender.Reentrancy.selector));
        assertEq(assetA.balanceOf(to), ONE);
        assertEq(earnA.balanceOf(to), 0);
    }

    function _routerListing(address spender) internal returns (ZoneRouter) {
        ZoneRouter.Mode memory mode;
        mode.zoneId = ZONE_A;
        mode.enabledOps = uint8(1 << 2);
        mode.spenders = new address[](1);
        mode.spenders[0] = spender;
        return ZoneRouter(factory.deploy(mode));
    }

    /// @dev Calls `spendFrom` as `sendRouter`, after the test sent the spender its input as the router would.
    function _spend(address token, uint256 maxInput, bytes memory data) internal {
        vm.prank(address(sendRouter));
        plainSends.spendFrom(token, maxInput, data);
    }

    function _sendTo(address recipient_, address token, uint256 amount, address vault)
        internal
        pure
        returns (bytes memory)
    {
        return abi.encode(
            SendSpender.Send({ to: recipient_, token: token, amount: uint128(amount), vault: vault, ref: REF })
        );
    }

    /// @dev Deploys through an external call, so `vm.expectRevert` checks this one construction and the test
    ///      goes on to the next case.
    function deploySendSpender(address routerFactory, IEarnVault vault, IPropAMMVenue pool, bytes32 customerId)
        external
        returns (address)
    {
        return address(new SendSpender(routerFactory, vault, pool, customerId));
    }
}
