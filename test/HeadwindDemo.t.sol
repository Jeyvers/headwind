// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {console2} from "forge-std/console2.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";

import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {Constants} from "@uniswap/v4-core/test/utils/Constants.sol";
import {IPositionManager} from "@uniswap/v4-periphery/src/interfaces/IPositionManager.sol";

import {EasyPosm} from "./utils/libraries/EasyPosm.sol";

import {BaseTest} from "./utils/BaseTest.sol";

import {Headwind} from "../src/Headwind.sol";

/// @notice A narrated walkthrough of Headwind. Run it with:
///     forge test --match-contract HeadwindDemo -vv
contract HeadwindDemo is BaseTest {
    using EasyPosm for IPositionManager;

    uint64 constant NOTICE = 2 days;
    uint64 constant WINDOW = 1 days;

    Currency currency0;
    Currency currency1;
    PoolKey poolKey;
    Headwind hook;

    address curator = makeAddr("curator");
    address alice = makeAddr("alice");
    address bob = makeAddr("bob");

    function setUp() public {
        deployArtifactsAndLabel();
        (currency0, currency1) = deployCurrencyPair();

        address flags = address(
            uint160(Hooks.BEFORE_INITIALIZE_FLAG | Hooks.BEFORE_ADD_LIQUIDITY_FLAG | Hooks.BEFORE_REMOVE_LIQUIDITY_FLAG)
                ^ (0x7777 << 144)
        );
        deployCodeTo("Headwind.sol:Headwind", abi.encode(poolManager, curator, -600, 600, NOTICE, WINDOW), flags);
        hook = Headwind(payable(flags));

        poolKey = PoolKey(currency0, currency1, 3000, 60, IHooks(hook));
        vm.prank(curator);
        poolManager.initialize(poolKey, Constants.SQRT_PRICE_1_1);

        _fund(alice);
        _fund(bob);
    }

    function test_Demo() public {
        _title("1. SETUP");
        console2.log("Pool: TOKEN0/TOKEN1, 0.30% fee, price 1:1");
        console2.log("Curator manages one shared position. Starting range: ticks [-600, 600]");
        console2.log("Notice period: 2 days. Execution window after that: 1 day");

        _title("2. ALICE AND BOB DEPOSIT THROUGH THE HOOK");
        _deposit(alice, 10_000e18);
        _deposit(bob, 10_000e18);
        _logShares();

        _title("3. NOBODY CAN BYPASS THE HOOK");
        try this.addLiquidityDirectly() {
            console2.log("Direct add succeeded (unexpected)");
        } catch (bytes memory reason) {
            // The PoolManager wraps the hook's error, so look for its selector inside the revert data.
            require(_contains(reason, Headwind.LiquidityOnlyViaHook.selector), "unexpected revert");
            console2.log("Adding liquidity straight to the pool: REVERTED (LiquidityOnlyViaHook)");
        }

        _title("4. TRADERS SWAP, THE POSITION EARNS FEES");
        _swap(true, 20e18);
        _swap(false, 20e18);
        console2.log("Two 20-token swaps through the pool");

        _title("5. CURATOR ANNOUNCES A RANGE CHANGE");
        vm.prank(curator);
        hook.announceRangeChange(0, 1200, TickMath.getSqrtPriceAtTick(-60), TickMath.getSqrtPriceAtTick(60));
        console2.log("New range: ticks [0, 1200]. A bet that the price goes up");
        console2.log("Price must be within ticks [-60, 60] at execution (committed up front)");
        console2.log("Executable in 2 days; anyone can read this on-chain now");

        _title("6. CURATOR TRIES TO SKIP THE WAIT");
        vm.prank(curator);
        try hook.executeRangeChange() {
            console2.log("Executed early (unexpected)");
        } catch (bytes memory reason) {
            require(bytes4(reason) == Headwind.NoticePeriodActive.selector, "unexpected revert");
            console2.log("executeRangeChange(): REVERTED (NoticePeriodActive)");
        }

        _title("7. BOB DISAGREES AND LEAVES DURING THE NOTICE PERIOD");
        vm.warp(block.timestamp + 6 hours);
        (uint256 b0, uint256 b1) = _balances(bob);
        uint256 bobShares = hook.sharesOf(bob);
        vm.prank(bob);
        hook.withdraw(bobShares, 0, 0, block.timestamp);
        (uint256 b0After, uint256 b1After) = _balances(bob);
        console2.log("6 hours later Bob withdraws everything, with his share of fees:");
        _logAmount("  Bob received TOKEN0", b0After - b0);
        _logAmount("  Bob received TOKEN1", b1After - b1);
        _logShares();

        _title("8. NOTICE PERIOD OVER: CURATOR EXECUTES");
        vm.warp(block.timestamp + NOTICE);
        vm.prank(curator);
        hook.executeRangeChange();
        console2.log("Range moved to:");
        console2.log("  tickLower", hook.tickLower());
        console2.log("  tickUpper", hook.tickUpper());
        console2.log("Only Alice, who chose to stay, was moved");
        (uint256 owed0, uint256 owed1) = hook.owed(alice);
        console2.log("Tokens that didn't fit the new range are credited to Alice:");
        _logAmount("  Alice can claim TOKEN0", owed0);
        _logAmount("  Alice can claim TOKEN1", owed1);

        _title("9. ALICE COLLECTS");
        vm.prank(alice);
        (uint256 c0, uint256 c1) = hook.collect();
        _logAmount("  Alice collected TOKEN0", c0);
        _logAmount("  Alice collected TOKEN1", c1);
        console2.log("Her remaining shares still back the position in the new range");
        _logShares();
    }

    /// @dev External so the demo can catch its revert.
    function addLiquidityDirectly() external {
        positionManager.mint(
            poolKey, -600, 600, 1e18, type(uint256).max, type(uint256).max, address(this), block.timestamp, ""
        );
    }

    // ---------------------------------------------------------------
    // Helpers
    // ---------------------------------------------------------------

    function _fund(address who) internal {
        MockERC20(Currency.unwrap(currency0)).mint(who, 1_000_000 ether);
        MockERC20(Currency.unwrap(currency1)).mint(who, 1_000_000 ether);
        vm.startPrank(who);
        MockERC20(Currency.unwrap(currency0)).approve(address(hook), type(uint256).max);
        MockERC20(Currency.unwrap(currency1)).approve(address(hook), type(uint256).max);
        vm.stopPrank();
    }

    function _deposit(address who, uint128 liquidity) internal {
        (uint256 a0, uint256 a1) = _balances(who);
        vm.prank(who);
        hook.deposit(liquidity, type(uint256).max, type(uint256).max, block.timestamp);
        (uint256 a0After, uint256 a1After) = _balances(who);
        console2.log(who == alice ? "Alice deposits:" : "Bob deposits:");
        _logAmount("  TOKEN0", a0 - a0After);
        _logAmount("  TOKEN1", a1 - a1After);
    }

    function _swap(bool zeroForOne, uint256 amountIn) internal {
        swapRouter.swapExactTokensForTokens({
            amountIn: amountIn,
            amountOutMin: 0,
            zeroForOne: zeroForOne,
            poolKey: poolKey,
            hookData: Constants.ZERO_BYTES,
            receiver: address(this),
            deadline: block.timestamp + 1
        });
    }

    function _contains(bytes memory data, bytes4 selector) internal pure returns (bool) {
        for (uint256 i = 0; i + 4 <= data.length; i++) {
            if (bytes4(data[i]) == selector[0] && data[i + 1] == selector[1] && data[i + 2] == selector[2]
                && data[i + 3] == selector[3]) return true;
        }
        return false;
    }

    function _balances(address who) internal view returns (uint256, uint256) {
        return (currency0.balanceOf(who), currency1.balanceOf(who));
    }

    function _logShares() internal view {
        console2.log("Shares: Alice / Bob / total");
        console2.log(
            string.concat(
                "  ",
                _fmt(hook.sharesOf(alice)),
                " / ",
                _fmt(hook.sharesOf(bob)),
                " / ",
                _fmt(hook.totalShares())
            )
        );
    }

    function _title(string memory s) internal pure {
        console2.log("");
        console2.log(string.concat("=== ", s, " ==="));
    }

    function _logAmount(string memory label, uint256 amount) internal pure {
        console2.log(string.concat(label, ": ", _fmt(amount)));
    }

    /// @dev 18-decimal amount to a string with 4 decimals.
    function _fmt(uint256 amount) internal pure returns (string memory) {
        uint256 whole = amount / 1e18;
        uint256 frac = (amount % 1e18) / 1e14;
        string memory f = vm.toString(frac);
        while (bytes(f).length < 4) f = string.concat("0", f);
        return string.concat(vm.toString(whole), ".", f);
    }
}
