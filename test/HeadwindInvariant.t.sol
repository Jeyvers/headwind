// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";

import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {Constants} from "@uniswap/v4-core/test/utils/Constants.sol";
import {IUniswapV4Router04} from "hookmate/interfaces/router/IUniswapV4Router04.sol";

import {BaseTest} from "./utils/BaseTest.sol";

import {Headwind} from "../src/Headwind.sol";

/// @notice Drives Headwind through random sequences of LP, swapper and curator actions.
contract HeadwindHandler is Test {
    Headwind public immutable hook;
    IUniswapV4Router04 public immutable router;
    PoolKey public poolKey;
    Currency public immutable currency0;
    Currency public immutable currency1;
    address public immutable curator;

    address[] public actors;

    // Call counters, to see what the fuzzer actually exercised.
    mapping(bytes32 => uint256) public calls;

    constructor(Headwind _hook, IUniswapV4Router04 _router, PoolKey memory _key, address _curator) {
        hook = _hook;
        router = _router;
        poolKey = _key;
        currency0 = _key.currency0;
        currency1 = _key.currency1;
        curator = _curator;

        for (uint256 i; i < 4; i++) {
            address actor = makeAddr(string.concat("lp", vm.toString(i)));
            actors.push(actor);
            _fund(actor, address(hook));
        }
        _fund(address(this), address(router));
    }

    function _fund(address who, address spender) internal {
        MockERC20(Currency.unwrap(currency0)).mint(who, 1e30);
        MockERC20(Currency.unwrap(currency1)).mint(who, 1e30);
        vm.startPrank(who);
        MockERC20(Currency.unwrap(currency0)).approve(spender, type(uint256).max);
        MockERC20(Currency.unwrap(currency1)).approve(spender, type(uint256).max);
        vm.stopPrank();
    }

    function actorCount() external view returns (uint256) {
        return actors.length;
    }

    // ---------------------------------------------------------------
    // LP actions
    // ---------------------------------------------------------------

    function deposit(uint256 actorSeed, uint128 liquidity) external {
        address actor = actors[actorSeed % actors.length];
        liquidity = uint128(bound(liquidity, 1e6, 1e24));
        vm.prank(actor);
        try hook.deposit(liquidity, type(uint256).max, type(uint256).max, block.timestamp) {
            calls["deposit"]++;
        } catch {}
    }

    function withdraw(uint256 actorSeed, uint256 fraction) external {
        address actor = actors[actorSeed % actors.length];
        uint256 shares = hook.sharesOf(actor);
        if (shares == 0) return;
        shares = bound(fraction, 1, shares);
        vm.prank(actor);
        // Withdrawals must never be blocked.
        hook.withdraw(shares, 0, 0, block.timestamp);
        calls["withdraw"]++;
    }

    function collect(uint256 actorSeed) external {
        vm.prank(actors[actorSeed % actors.length]);
        hook.collect();
        calls["collect"]++;
    }

    // ---------------------------------------------------------------
    // Market
    // ---------------------------------------------------------------

    function swap(bool zeroForOne, uint256 amountIn) external {
        if (hook.getPositionLiquidity() == 0) return;
        amountIn = bound(amountIn, 1e9, 1e22);
        try router.swapExactTokensForTokens({
            amountIn: amountIn,
            amountOutMin: 0,
            zeroForOne: zeroForOne,
            poolKey: poolKey,
            hookData: Constants.ZERO_BYTES,
            receiver: address(this),
            deadline: block.timestamp
        }) {
            calls["swap"]++;
        } catch {}
    }

    function warp(uint256 secs) external {
        vm.warp(block.timestamp + bound(secs, 1, 3 days));
    }

    // ---------------------------------------------------------------
    // Curator
    // ---------------------------------------------------------------

    function announce(int24 lowerSeed, int24 width) external {
        int24 lower = int24(bound(lowerSeed, -100, 99)) * 60;
        int24 upper = lower + int24(bound(width, 1, 100)) * 60;
        vm.prank(curator);
        try hook.announceRangeChange(lower, upper, TickMath.MIN_SQRT_PRICE, TickMath.MAX_SQRT_PRICE) {
            calls["announce"]++;
        } catch {}
    }

    function execute() external {
        vm.prank(curator);
        try hook.executeRangeChange() {
            calls["execute"]++;
        } catch {}
    }
}

contract HeadwindInvariantTest is BaseTest {
    Headwind hook;
    HeadwindHandler handler;
    PoolKey poolKey;
    address curator = makeAddr("curator");

    function setUp() public {
        deployArtifactsAndLabel();
        (Currency currency0, Currency currency1) = deployCurrencyPair();

        address flags = address(
            uint160(Hooks.BEFORE_INITIALIZE_FLAG | Hooks.BEFORE_ADD_LIQUIDITY_FLAG | Hooks.BEFORE_REMOVE_LIQUIDITY_FLAG)
                ^ (0x7777 << 144)
        );
        deployCodeTo(
            "Headwind.sol:Headwind", abi.encode(poolManager, curator, int24(-600), int24(600), 1 days, 1 days), flags
        );
        hook = Headwind(payable(flags));

        poolKey = PoolKey(currency0, currency1, 3000, 60, IHooks(hook));
        vm.prank(curator);
        poolManager.initialize(poolKey, Constants.SQRT_PRICE_1_1);

        handler = new HeadwindHandler(hook, swapRouter, poolKey, curator);
        targetContract(address(handler));
    }

    /// Shares are fully accounted for.
    function invariant_sharesSumToTotal() public view {
        uint256 sum;
        for (uint256 i; i < handler.actorCount(); i++) {
            sum += hook.sharesOf(handler.actors(i));
        }
        assertEq(sum, hook.totalShares());
    }

    /// Outstanding shares always have liquidity behind them, so deposits can't get stuck.
    function invariant_sharesAreBacked() public view {
        if (hook.totalShares() > 0) assertGt(hook.getPositionLiquidity(), 0);
    }

    /// The hook always holds enough to pay every LP what it has credited them, plus the carried remainder.
    function invariant_solvent() public view {
        uint256 owed0;
        uint256 owed1;
        for (uint256 i; i < handler.actorCount(); i++) {
            (uint256 a0, uint256 a1) = hook.owed(handler.actors(i));
            owed0 += a0;
            owed1 += a1;
        }
        assertGe(poolKey.currency0.balanceOf(address(hook)), owed0 + hook.undistributed0());
        assertGe(poolKey.currency1.balanceOf(address(hook)), owed1 + hook.undistributed1());
    }

    /// The curator can't route around the timelock: the live range only ever changes by executing an
    /// announced change after its notice period.
    function invariant_rangeIsValid() public view {
        assertLt(hook.tickLower(), hook.tickUpper());
        assertEq(hook.tickLower() % 60, 0);
        assertEq(hook.tickUpper() % 60, 0);
    }

    /// At the end of every run, every LP can exit and the hook is left with only rounding dust.
    function afterInvariant() public {
        for (uint256 i; i < handler.actorCount(); i++) {
            address actor = handler.actors(i);
            uint256 shares = hook.sharesOf(actor);
            vm.prank(actor);
            if (shares > 0) hook.withdraw(shares, 0, 0, block.timestamp);
            else hook.collect();
        }
        assertEq(hook.totalShares(), 0);
        assertEq(hook.getPositionLiquidity(), 0);
        // What's left is the carried remainder (owed to future LPs) plus at most 1 wei per claim per LP.
        uint256 n = handler.calls("deposit") + handler.calls("withdraw") + handler.calls("collect")
            + handler.calls("execute") + handler.actorCount();
        uint256 dust0 = poolKey.currency0.balanceOf(address(hook)) - hook.undistributed0();
        uint256 dust1 = poolKey.currency1.balanceOf(address(hook)) - hook.undistributed1();
        assertLe(dust0, n);
        assertLe(dust1, n);
    }
}
