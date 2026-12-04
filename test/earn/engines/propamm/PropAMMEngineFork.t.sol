// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

import { PropAMMEngine } from "../../../../src/earn/engines/propamm/PropAMMEngine.sol";
import { IEarnVault } from "../../../../src/interfaces/earn/IEarnVault.sol";
import { EarnEngineForkTest, MainnetEarn } from "../../helpers/EarnForkTestBase.sol";

/// @notice The live EarnVault on USDC.e whose PropAMMEngine trades on a real DirectPropAMM pool: the shared
///         checks, after confirming the pool admits the engine and holds inventory for the test's trades.
/// @dev forge test --match-path 'test/earn/engines/*/*Fork.t.sol' --fork-url https://rpc.tempo.xyz --hardfork tempo:<active>
contract PropAMMEngineLiveForkTest is EarnEngineForkTest {
    address internal constant EARN_VAULT = 0xa312511B2F71F7b78a41BC0cE4f4fF2872caFCc3;
    address internal constant POOL = 0x2C22026217d2275F1883FEbF161863dC0b0A43B2;

    function _vault() internal pure override returns (IEarnVault) {
        return IEarnVault(EARN_VAULT);
    }

    /// @dev The pool pays the rounding credit earlier trades on the engine's route accrued, which the
    ///      engine's previews omit (docs/earn/modules/propamm.md#pricing-and-rounding-credit).
    function _roundingCredit() internal pure override returns (uint256) {
        return 10;
    }

    function test_fork_poolAdmitsTheEngineWithInventory() public onlyFork {
        PropAMMEngine engine = PropAMMEngine(vault.engine());
        assertEq(address(engine.pool()), POOL, "pool");
        assertEq(engine.asset(), MainnetEarn.USDCE, "quote asset");
        assertEq(engine.earnVault(), address(vault), "bound EarnVault");
        (bool paused, bool admitted,, uint256 venueCash, uint256 venueBase) = engine.liquidityStatus();
        assertFalse(paused, "pool paused");
        assertTrue(admitted, "engine not admitted as taker and recipient");
        assertGe(venueCash, amount, "quote inventory below the test's exit");
        assertGe(engine.valueOf(venueBase), amount, "base inventory below the test's entry");
        assertTrue(engine.isFeeValuationFresh(), "oracle report older than the engine accepts");
    }
}
