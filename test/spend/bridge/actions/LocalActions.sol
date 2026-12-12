// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

import { ERC1967Proxy } from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import { SpenderFactory } from "bridge-spender/src/SpenderFactory.sol";
import { IFactory } from "bridge-spender/src/lib/IFactory.sol";
import { ISpenderHandler, SpenderStatus } from "bridge-spender/src/ISpenderHandler.sol";

import { IEarnVault } from "../../../../src/interfaces/earn/IEarnVault.sol";
import { IZonePortal, EncryptedDepositPayload } from "../../../../src/interfaces/external/tempo/IZone.sol";
import { IActionAdmission } from "../../../../src/interfaces/zone/IZoneAction.sol";
import { BridgeAction } from "../../../../src/spend/providers/bridge/BridgeAction.sol";
import { SpenderTempoSpend } from "../../../../src/spend/providers/bridge/SpenderTempoSpend.sol";
import { EarnAction } from "../../../../src/zone/actions/EarnAction.sol";

/// @dev Only for the disposable E2E chain. Its pinned Portal has neither an org nor a nonce return.
///      The harness supplies one synthetic org and stages an encrypted deposit to the test wallet.
///      No receiver in src/ accepts this substitute. This does NOT prove native private return binding.
abstract contract LocalReturn {
    address private immutable _operator = msg.sender;
    uint256 private _key;
    EncryptedDepositPayload private _encrypted;
    address private _wallet;

    constructor() {
        require(block.chainid == 1337);
    }

    function stage(uint256 key, EncryptedDepositPayload calldata encrypted, address wallet) external {
        require(msg.sender == _operator && _wallet == address(0) && wallet != address(0));
        _key = key;
        _encrypted = encrypted;
        _wallet = wallet;
    }

    function _deposit(address portal, address token, uint128 amount) internal returns (bytes32) {
        address wallet = _wallet;
        require(wallet != address(0));
        delete _wallet;
        return IZonePortal(portal).depositEncrypted(token, amount, _key, _encrypted, wallet);
    }
}

contract LocalEarnAction is EarnAction, LocalReturn {
    constructor(Route memory route, Direction side, address payout, IActionAdmission gate)
        EarnAction(route, side, payout, gate)
    { }

    function _actionOrg(address) internal view override returns (uint64) {
        return direction == Direction.Deposit ? 1 : 0;
    }

    function _returnToZone(address portal, uint128 amount) internal override returns (bytes32) {
        return _deposit(portal, outputToken, amount);
    }
}

contract LocalBridgeAction is BridgeAction, LocalReturn {
    constructor(Program memory program, address token, IEarnVault vault_, IActionAdmission gate)
        BridgeAction(program, token, vault_, gate)
    { }

    function _actionOrg(address) internal pure override returns (uint64) {
        return 1;
    }

    function _returnToZone(address portal, uint128 amount) internal override returns (bytes32) {
        return _deposit(portal, outputToken, amount);
    }
}

/// @dev The actual vendored proxy, clone and TS handler. All administrative roles are disposable.
contract LocalProgram {
    SpenderFactory public immutable factory;

    constructor(bytes32 id, address payee, address vault) {
        require(block.chainid == 1337);
        factory = SpenderFactory(
            address(
                new ERC1967Proxy(
                    address(new SpenderFactory()),
                    abi.encodeCall(SpenderFactory.initialize, (address(this), address(this), address(this)))
                )
            )
        );
        factory.setSpenderHandler("TS", ISpenderHandler(address(new SpenderTempoSpend(IFactory(address(factory))))));
        factory.updateSpenderHandlerStatus("TS", SpenderStatus.Enabled);
        factory.grantRole(factory.MANAGER_ROLE(), address(this));
        address[] memory destinations = new address[](1);
        destinations[0] = payee;
        factory.createSpender(id, destinations);
        if (vault != address(0)) factory.governorCall(id, abi.encodePacked("TSUV", uint8(1), vault));
    }
}
