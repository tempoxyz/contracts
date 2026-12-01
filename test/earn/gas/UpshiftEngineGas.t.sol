// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

import { Test, console2 } from "forge-std/Test.sol";
import { EarnVault } from "../../../src/earn/core/EarnVault.sol";
import { UpshiftEngine } from "../../../src/earn/engines/upshift/UpshiftEngine.sol";
import { CoreMockToken, earnVaultTestNoFees } from "../helpers/EarnVaultMocks.sol";
import { EarnVaultTestDeployer } from "../helpers/EarnVaultTestDeployer.sol";
import { MockUpshiftShareToken, MockUpshiftVault } from "../helpers/UpshiftEngineMocks.sol";

contract UpshiftEngineGasTest is Test {
    CoreMockToken usdc;
    MockUpshiftShareToken receipt;
    MockUpshiftVault upshift;
    UpshiftEngine engine;
    EarnVault earnVault;
    CoreMockToken earnShare;
    address user = address(0xA11CE);
    bytes32 openRequest;

    function setUp() public {
        vm.warp(1_800_000_000);
        usdc = new CoreMockToken("USDC.e", "USDC.e", 6);
        receipt = new MockUpshiftShareToken("Upshift USD", "upUSD", 6);
        upshift = new MockUpshiftVault(address(usdc), address(receipt));
        receipt.setVault(address(upshift));
        engine = new UpshiftEngine(upshift, address(this), 2 days, "Upshift USD", "upUSD");
        earnShare = new CoreMockToken("Earn Share", "EARN", 6);
        earnVault =
            EarnVaultTestDeployer.deploy(address(engine), address(earnShare), address(this), earnVaultTestNoFees());
        engine.initializeEarnVault(address(earnVault));
        usdc.mint(user, 1000e6);
        vm.startPrank(user);
        usdc.approve(address(earnVault), type(uint256).max);
        earnShare.approve(address(earnVault), type(uint256).max);
        earnVault.deposit(105e6, user, 1);
        openRequest = earnVault.requestRedeem(10e6, bytes(""));
        vm.stopPrank();
        vm.warp(block.timestamp + 2 days);
        upshift.updateTotalAssets(0);
    }

    function testGasUpshiftSteadyDeposit() public {
        vm.prank(user);
        uint256 g = gasleft();
        earnVault.deposit(105e6, user, 1);
        console2.log("upshift.deposit.steady", g - gasleft());
    }

    function testGasUpshiftSteadyRedeem() public {
        vm.prank(user);
        uint256 g = gasleft();
        earnVault.redeem(10e6, user, 1);
        console2.log("upshift.redeem.steady", g - gasleft());
    }

    function testGasUpshiftRequestRedeem() public {
        vm.prank(user);
        uint256 g = gasleft();
        earnVault.requestRedeem(10e6, bytes(""));
        console2.log("upshift.requestRedeem", g - gasleft());
    }

    function testGasUpshiftSettleRedeem() public {
        uint256 g = gasleft();
        engine.settleRedeem(openRequest);
        console2.log("upshift.settleRedeem", g - gasleft());
    }
}
