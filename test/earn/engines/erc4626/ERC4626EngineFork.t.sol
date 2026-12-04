// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

import { EarnVault } from "../../../../src/earn/core/EarnVault.sol";
import { ERC4626Engine, IERC4626Vault } from "../../../../src/earn/engines/erc4626/ERC4626Engine.sol";
import { IEarnVault } from "../../../../src/interfaces/earn/IEarnVault.sol";
import { EarnEngineForkTest, IForkToken, MainnetEarn } from "../../helpers/EarnForkTestBase.sol";
import { FeeConfig, FixedFeeRecipient } from "../../../../src/interfaces/earn/EarnFeeTypes.sol";
import { CoreMockToken } from "../../helpers/EarnVaultMocks.sol";
import { EarnVaultTestDeployer } from "../../helpers/EarnVaultTestDeployer.sol";

/// @dev The Morpho Vault V2 over OUSD on Tempo mainnet, and the live EarnVault whose ERC4626Engine holds it.
library MainnetERC4626 {
    address internal constant VENUE = 0x0D136e26B4D9e4836fc5cb202baeb49Cb6f5df48;
    address internal constant EARN_VAULT = 0x23D26636B00195204D25F85Bb3FF692Cd68DD7ce;
}

/// @notice ERC-4626 checks on top of the shared ones: the engine holds the real venue, and an existing venue
///         shareholder's in-kind entry mints no more than its shares redeem for.
abstract contract ERC4626ForkChecks is EarnEngineForkTest {
    function test_fork_engineHoldsTheVenue() public onlyFork {
        ERC4626Engine engine = ERC4626Engine(vault.engine());
        assertEq(address(engine.vault()), MainnetERC4626.VENUE, "venue");
        assertEq(engine.asset(), MainnetEarn.OUSD, "asset");
        assertEq(engine.earnVault(), address(vault), "bound EarnVault");
    }

    function test_fork_venueShareEntryMintsNoMoreThanTheSharesRedeemFor() public onlyFork {
        IERC4626Vault venue = IERC4626Vault(MainnetERC4626.VENUE);
        address engine = vault.engine();
        uint256 supplyBefore = vault.totalEarnShares();
        uint256 othersBefore = vault.previewRedeem(supplyBefore);
        uint256 venueHeld = venue.balanceOf(user);

        vm.startPrank(user);
        IForkToken(asset).approve(address(venue), amount);
        uint256 venueShares = venue.deposit(amount, user);
        IForkToken(address(venue)).approve(engine, venueShares);
        uint256 earnShares = vault.depositVenueShares(venueShares, user, 1);
        vm.stopPrank();

        uint256 preview = vault.previewRedeem(earnShares);
        assertLe(preview, venue.previewRedeem(venueShares), "entry minted more than the shares redeem for");
        assertEq(venue.balanceOf(user), venueHeld, "every venue share moved");
        assertTrue(vault.isAccountingAligned(), "aligned after the entry");

        vm.prank(user);
        uint256 assets = vault.redeem(earnShares, receiver, preview);
        assertLe(assets, amount, "withdrew more than deposited");
        assertGe(vault.previewRedeem(supplyBefore), othersBefore, "round trip diluted other holders");
        assertTrue(vault.isAccountingAligned(), "aligned after the redemption");
    }
}

/// @notice The live OUSD EarnVault and its deployed ERC4626Engine over the Morpho Vault V2.
/// @dev forge test --match-path 'test/earn/engines/*/*Fork.t.sol' --fork-url https://rpc.tempo.xyz --hardfork tempo:<active>
contract ERC4626EngineLiveForkTest is ERC4626ForkChecks {
    function _vault() internal pure override returns (IEarnVault) {
        return IEarnVault(MainnetERC4626.EARN_VAULT);
    }
}

/// @notice This checkout's ERC4626Engine and EarnVault over the same Morpho Vault V2, so a source change is
///         checked against the real venue before any release.
contract ERC4626EngineSourceForkTest is ERC4626ForkChecks {
    /// @dev Seeds a holder besides the one under test, so the dilution checks compare a nonzero supply's price.
    function setUp() public override {
        super.setUp();
        if (!forked) return;
        address holder = makeAddr("fork.holder");
        _fund(asset, holder, amount);
        vm.startPrank(holder);
        IForkToken(asset).approve(address(vault), amount);
        vault.deposit(amount, holder, 1);
        vm.stopPrank();
        vault.accrueFees();
        require(vault.totalEarnShares() != 0, "no other holder");
    }

    function _vault() internal override returns (IEarnVault) {
        ERC4626Engine engine = new ERC4626Engine(IERC4626Vault(MainnetERC4626.VENUE), address(this), "", "");
        CoreMockToken earnShare = new CoreMockToken("Earn Share", "ESH", 18);
        // A fee on yield, so the shared checks that entries and exits are not charged as yield can fail.
        FeeConfig memory fees;
        fees.fixedFeeCount = 1;
        fees.fixedFees[0] = FixedFeeRecipient({ account: makeAddr("fork.feeRecipient"), rateBps: 1000 });
        EarnVault earnVault = EarnVaultTestDeployer.deploy(address(engine), address(earnShare), address(this), fees);
        engine.initializeEarnVault(address(earnVault));
        // Both move OUSD, so they need its transfer policy's admission, as a deployment's members do.
        _admit(MainnetEarn.OUSD, address(engine));
        _admit(MainnetEarn.OUSD, address(earnVault));
        return IEarnVault(address(earnVault));
    }
}
