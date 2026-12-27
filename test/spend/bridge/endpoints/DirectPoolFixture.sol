// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

import { IEarnVault } from "../../../../src/interfaces/earn/IEarnVault.sol";
import { IPropAMMVenue } from "../../../../src/interfaces/external/propamm/IPropAMMVenue.sol";
import { MockRecipientRegistry } from "../../../earn/helpers/PropAMMEngineMocks.sol";
import { EndpointFixture } from "./EndpointFixture.sol";

/// @dev The owner's half of DirectPropAMM.
interface IDirectPoolAdmin is IPropAMMVenue {
    function setOracle(address oracle) external;
    function setTakerAllowed(address taker, bool allowed) external;
    function setRecipientAllowed(address recipient, bool allowed) external;
    function pause() external;
    function unpause() external;
    function roundingRouteKey(address taker, address recipient, bytes32 customerId) external view returns (bytes32);
}

/// @dev Always fresh and always at par.
contract ParOracle {
    uint8 public constant decimals = 8;

    function latestPrice() external view returns (uint256, uint256) {
        return (1e8, block.timestamp);
    }
}

/// @dev Routes that convert through the pinned DirectPropAMM build, on real TIP-20s.
abstract contract DirectPoolFixture is EndpointFixture {
    bytes32 internal constant CUSTOMER = "account";

    /// @dev Vault asset against the second token, stocked on both sides and open to both endpoints.
    function _directPool() internal returns (IDirectPoolAdmin pool) {
        // Built with the pool's own compiler, so deployed from the committed artifact.
        pool = IDirectPoolAdmin(
            deployCode(
                "test/earn/fixtures/propamm/DirectPropAMM.json",
                abi.encode(
                    address(usd),
                    address(unit),
                    address(new ParOracle()),
                    address(new MockRecipientRegistry()),
                    address(this),
                    address(this),
                    uint256(1 days),
                    uint256(50)
                )
            )
        );
        _mintUsd(address(pool), 1_000e6);
        unit.mint(address(pool), 1_000e6);
        unit.mint(address(first), 1_000e6);
        pool.setTakerAllowed(address(earn), true);
        pool.setTakerAllowed(address(cards), true);
        pool.setRecipientAllowed(address(earn), true);
        pool.setRecipientAllowed(address(cards), true);
        pool.unpause();
    }

    function _convertedPosition(IPropAMMVenue pool, bool deposit, bytes32 version) internal returns (bytes32) {
        address cash = address(unit);
        address share = address(earnShare);
        return earn.registerVault(
            _route(first, deposit ? cash : share, deposit ? share : cash),
            IEarnVault(address(earnVault)),
            pool,
            CUSTOMER,
            deposit,
            version
        );
    }

    function _convertedProgram(IPropAMMVenue pool, bytes32 version) internal returns (bytes32) {
        return cards.registerConvertedProgram(
            _route(first, address(earnShare), address(earnShare)),
            SPENDER_ID,
            settlement,
            address(unit),
            IEarnVault(address(earnVault)),
            pool,
            CUSTOMER,
            version
        );
    }
}
