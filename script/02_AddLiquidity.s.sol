// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {CurrencyLibrary, Currency} from "@uniswap/v4-core/src/types/Currency.sol";

import {BaseScript} from "./base/BaseScript.sol";

import {Headwind} from "../src/Headwind.sol";

/// @notice Deposits into an existing Headwind pool at the curator's current range.
contract AddLiquidityScript is BaseScript {
    using CurrencyLibrary for Currency;

    /////////////////////////////////////
    // --- Configure These ---
    /////////////////////////////////////

    uint256 public token0Amount = 1e18;
    uint256 public token1Amount = 1e18;

    /////////////////////////////////////

    function run() external {
        Headwind headwind = Headwind(payable(address(hookContract)));

        uint128 liquidity = headwind.getLiquidityForAmounts(token0Amount, token1Amount);

        // slippage limits
        uint256 amount0Max = token0Amount + 1 wei;
        uint256 amount1Max = token1Amount + 1 wei;
        uint256 valueToPass = currency0.isAddressZero() ? amount0Max : 0;

        vm.startBroadcast();
        if (!currency0.isAddressZero()) token0.approve(address(headwind), type(uint256).max);
        if (!currency1.isAddressZero()) token1.approve(address(headwind), type(uint256).max);

        headwind.deposit{value: valueToPass}(liquidity, amount0Max, amount1Max, block.timestamp + 60);
        vm.stopBroadcast();
    }
}
