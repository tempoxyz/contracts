// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

import { UpshiftEngine } from "../../../src/earn/engines/upshift/UpshiftEngine.sol";
import { IUpshiftVault } from "../../../src/interfaces/external/upshift/IUpshiftVault.sol";
import { FixtureScript } from "./FixtureScript.sol";
import { LocalUpshiftVault } from "./contracts/LocalUpshift.sol";

/// @notice The Upshift engine's local venue: a fee-free tokenized vault over the base asset, operated by
///         the deployer, and the engine over it.
contract DeployLocalUpshiftScript is FixtureScript {
    function vault(address asset) external broadcast {
        new LocalUpshiftVault(asset, _owner());
    }

    /// @param maxNavAge The engine's NAV age bound, above the fixture's run time since it never reports.
    function engine(IUpshiftVault vault_, uint64 maxNavAge) external broadcast {
        new UpshiftEngine(vault_, _owner(), maxNavAge, "Local Upshift Vault", "teUPS");
    }
}
