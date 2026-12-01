// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

import { UpshiftEngine } from "../../../src/earn/engines/upshift/UpshiftEngine.sol";
import { IUpshiftVault } from "../../../src/interfaces/external/upshift/IUpshiftVault.sol";
import { FixtureScript } from "./FixtureScript.sol";
import { LocalUpshiftShareToken, LocalUpshiftVault } from "./contracts/LocalUpshift.sol";

/// @notice The Upshift engine's local venue: a stand-in vault with its receipt token and nonzero
///         redemption fees, and the engine over it. The deployer is the vault's operator, so it can pay
///         a queued redemption early.
contract DeployLocalUpshiftScript is FixtureScript {
    uint256 private constant WITHDRAWAL_FEE_BPS = 10;
    uint256 private constant INSTANT_REDEMPTION_FEE_BPS = 20;

    function shareToken() external broadcast {
        new LocalUpshiftShareToken(_owner());
    }

    function vault(address asset, LocalUpshiftShareToken shareToken_) external broadcast {
        new LocalUpshiftVault(asset, address(shareToken_), _owner());
    }

    function configure(LocalUpshiftShareToken shareToken_, LocalUpshiftVault vault_) external broadcast {
        shareToken_.setVault(address(vault_));
        vault_.setFees(WITHDRAWAL_FEE_BPS, INSTANT_REDEMPTION_FEE_BPS);
    }

    function engine(IUpshiftVault vault_, uint64 maxNavAge) external broadcast {
        new UpshiftEngine(vault_, _owner(), maxNavAge, "Local Upshift Vault", "upLOCAL");
    }
}
