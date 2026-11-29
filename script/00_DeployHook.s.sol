// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {HookMiner} from "@uniswap/v4-periphery/src/utils/HookMiner.sol";

import {BaseScript} from "./base/BaseScript.sol";

import {Headwind} from "../src/Headwind.sol";

/// @notice Mines the address and deploys the Headwind hook contract
contract DeployHookScript is BaseScript {
    /////////////////////////////////////
    // --- Configure These ---
    /////////////////////////////////////
    int24 constant INITIAL_TICK_LOWER = -6000; // must be a multiple of the pool's tick spacing
    int24 constant INITIAL_TICK_UPPER = 6000;
    uint64 constant NOTICE_PERIOD = 2 days;
    uint64 constant EXECUTION_WINDOW = 1 days;
    /////////////////////////////////////

    function run() public {
        // hook contracts must have specific flags encoded in the address
        uint160 flags =
            uint160(Hooks.BEFORE_INITIALIZE_FLAG | Hooks.BEFORE_ADD_LIQUIDITY_FLAG | Hooks.BEFORE_REMOVE_LIQUIDITY_FLAG);

        // The deployer acts as curator.
        bytes memory constructorArgs = abi.encode(
            poolManager, deployerAddress, INITIAL_TICK_LOWER, INITIAL_TICK_UPPER, NOTICE_PERIOD, EXECUTION_WINDOW
        );

        // Mine a salt that will produce a hook address with the correct flags
        (address hookAddress, bytes32 salt) =
            HookMiner.find(CREATE2_FACTORY, flags, type(Headwind).creationCode, constructorArgs);

        // Deploy the hook using CREATE2
        vm.startBroadcast();
        Headwind headwind = new Headwind{salt: salt}(
            poolManager, deployerAddress, INITIAL_TICK_LOWER, INITIAL_TICK_UPPER, NOTICE_PERIOD, EXECUTION_WINDOW
        );
        vm.stopBroadcast();

        require(address(headwind) == hookAddress, "DeployHookScript: Hook Address Mismatch");
    }
}
