// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {CurrencyLibrary, Currency} from "@uniswap/v4-core/src/types/Currency.sol";

import {BaseScript} from "./base/BaseScript.sol";

import {Headwind} from "../src/Headwind.sol";

/// @notice Creates the Headwind pool and makes the first deposit through the hook.
/// @dev Headwind blocks liquidity added through the PositionManager, so LPs always go through `deposit`.
contract CreatePoolAndAddLiquidityScript is BaseScript {
    using CurrencyLibrary for Currency;

    /////////////////////////////////////
    // --- Configure These ---
    /////////////////////////////////////

    uint24 lpFee = 3000; // 0.30%
    int24 tickSpacing = 60; // the hook's range must be a multiple of this
    uint160 startingPrice = 2 ** 96; // Starting price, sqrtPriceX96; floor(sqrt(1) * 2^96)

    // --- deposit configuration --- //
    uint256 public token0Amount = 100e18;
    uint256 public token1Amount = 100e18;
    /////////////////////////////////////

    function run() external {
        Headwind headwind = Headwind(payable(address(hookContract)));

        PoolKey memory poolKey = PoolKey({
            currency0: currency0,
            currency1: currency1,
            fee: lpFee,
            tickSpacing: tickSpacing,
            hooks: hookContract
        });

        vm.startBroadcast();
        poolManager.initialize(poolKey, startingPrice);

        // The position's range is set by the hook, so liquidity is computed from the hook's current range.
        uint128 liquidity = headwind.getLiquidityForAmounts(token0Amount, token1Amount);

        _approveHook(address(headwind));
        uint256 valueToPass = currency0.isAddressZero() ? token0Amount + 1 : 0;
        headwind.deposit{value: valueToPass}(liquidity, token0Amount + 1, token1Amount + 1, block.timestamp + 3600);
        vm.stopBroadcast();
    }

    function _approveHook(address hook) internal {
        if (!currency0.isAddressZero()) token0.approve(hook, type(uint256).max);
        if (!currency1.isAddressZero()) token1.approve(hook, type(uint256).max);
    }
}
