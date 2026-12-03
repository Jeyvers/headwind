// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";

import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {HookMiner} from "@uniswap/v4-periphery/src/utils/HookMiner.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {Constants} from "@uniswap/v4-core/test/utils/Constants.sol";
import {IPositionManager} from "@uniswap/v4-periphery/src/interfaces/IPositionManager.sol";

import {EasyPosm} from "./utils/libraries/EasyPosm.sol";
import {BaseTest} from "./utils/BaseTest.sol";

import {Headwind} from "../src/Headwind.sol";

contract HeadwindTest is BaseTest {
    using EasyPosm for IPositionManager;
    using StateLibrary for IPoolManager;

    uint64 constant NOTICE = 2 days;
    uint64 constant WINDOW = 1 days;
    int24 constant LOWER = -600;
    int24 constant UPPER = 600;

    Currency currency0;
    Currency currency1;
    PoolKey poolKey;
    PoolId poolId;
    Headwind hook;

    address curator = makeAddr("curator");
    address alice = makeAddr("alice");
    address bob = makeAddr("bob");

    function setUp() public {
        deployArtifactsAndLabel();
        (currency0, currency1) = deployCurrencyPair();

        address flags = address(
            uint160(Hooks.BEFORE_INITIALIZE_FLAG | Hooks.BEFORE_ADD_LIQUIDITY_FLAG | Hooks.BEFORE_REMOVE_LIQUIDITY_FLAG)
                ^ (0x4444 << 144)
        );
        deployCodeTo(
            "Headwind.sol:Headwind", abi.encode(poolManager, curator, LOWER, UPPER, NOTICE, WINDOW), flags
        );
        hook = Headwind(payable(flags));

        poolKey = PoolKey(currency0, currency1, 3000, 60, IHooks(hook));
        poolId = poolKey.toId();
        vm.prank(curator);
        poolManager.initialize(poolKey, Constants.SQRT_PRICE_1_1);

        _fund(alice);
        _fund(bob);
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

    function _deposit(address who, uint128 liquidity) internal returns (uint256 shares) {
        vm.prank(who);
        shares = hook.deposit(liquidity, type(uint256).max, type(uint256).max, block.timestamp);
    }

    function _withdrawAll(address who) internal returns (uint256 amount0, uint256 amount1) {
        uint256 shares = hook.sharesOf(who);
        vm.prank(who);
        (amount0, amount1) = hook.withdraw(shares, 0, 0, block.timestamp);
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

    function _balances(address who) internal view returns (uint256, uint256) {
        return (currency0.balanceOf(who), currency1.balanceOf(who));
    }

    function _positionLiquidity(int24 lower, int24 upper) internal view returns (uint128 liquidity) {
        (liquidity,,) = poolManager.getPositionInfo(poolId, address(hook), lower, upper, bytes32(0));
    }

    function _execute() internal {
        vm.prank(curator);
        hook.executeRangeChange();
    }

    // ---------------------------------------------------------------
    // Deposits and the liquidity gate
    // ---------------------------------------------------------------

    function test_DepositMintsSharesAndAddsLiquidity() public {
        (uint256 a0Before, uint256 a1Before) = _balances(alice);
        uint256 shares = _deposit(alice, 100e18);

        assertEq(shares, 100e18);
        assertEq(hook.totalShares(), 100e18);
        assertEq(hook.getPositionLiquidity(), 100e18);
        assertEq(poolManager.getLiquidity(poolId), 100e18);

        (uint256 a0After, uint256 a1After) = _balances(alice);
        assertGt(a0Before - a0After, 0);
        assertGt(a1Before - a1After, 0);
    }

    function test_SecondDepositGetsProportionalShares() public {
        _deposit(alice, 100e18);
        assertEq(_deposit(bob, 50e18), 50e18);
        assertEq(hook.getPositionLiquidity(), 150e18);
    }

    function test_RevertWhen_DepositExceedsMaxAmounts() public {
        vm.prank(alice);
        vm.expectRevert(Headwind.SlippageExceeded.selector);
        hook.deposit(100e18, 1, 1, block.timestamp);
    }

    function test_RevertWhen_AddingLiquidityOutsideHook() public {
        // Wrapped in an external call: EasyPosm.mint makes view calls before the mint itself.
        vm.expectRevert();
        this.mintViaPositionManager();
    }

    function mintViaPositionManager() external {
        positionManager.mint(
            poolKey, LOWER, UPPER, 1e18, type(uint256).max, type(uint256).max, address(this), block.timestamp, ""
        );
    }

    function test_RevertWhen_SecondPoolInitialized() public {
        PoolKey memory other = PoolKey(currency0, currency1, 500, 10, IHooks(hook));
        vm.prank(curator);
        vm.expectRevert();
        poolManager.initialize(other, Constants.SQRT_PRICE_1_1);
    }

    /// A notice period shorter than the floor would give LPs no real chance to exit.
    function test_RevertWhen_NoticePeriodBelowMinimum() public {
        uint64 tooShort = hook.MIN_NOTICE_PERIOD() - 1;
        uint160 flags =
            uint160(Hooks.BEFORE_INITIALIZE_FLAG | Hooks.BEFORE_ADD_LIQUIDITY_FLAG | Hooks.BEFORE_REMOVE_LIQUIDITY_FLAG);
        // Mine a valid hook address so the constructor gets past the PoolManager's address check.
        (, bytes32 salt) = HookMiner.find(
            address(this),
            flags,
            type(Headwind).creationCode,
            abi.encode(poolManager, curator, LOWER, UPPER, tooShort, WINDOW)
        );
        vm.expectRevert(abi.encodeWithSelector(Headwind.NoticePeriodTooShort.selector, hook.MIN_NOTICE_PERIOD()));
        new Headwind{salt: salt}(poolManager, curator, LOWER, UPPER, tooShort, WINDOW);
    }

    function test_NoticePeriodAtMinimumIsAllowed() public {
        address flags = address(
            uint160(Hooks.BEFORE_INITIALIZE_FLAG | Hooks.BEFORE_ADD_LIQUIDITY_FLAG | Hooks.BEFORE_REMOVE_LIQUIDITY_FLAG)
                ^ (0x5555 << 144)
        );
        deployCodeTo(
            "Headwind.sol:Headwind", abi.encode(poolManager, curator, LOWER, UPPER, hook.MIN_NOTICE_PERIOD(), WINDOW), flags
        );
        assertEq(Headwind(payable(flags)).noticePeriod(), 1 hours);
    }

    /// Deploying and initializing are separate transactions; nobody else can grab the hook in between.
    function test_RevertWhen_NonCuratorInitializes() public {
        address flags = address(
            uint160(Hooks.BEFORE_INITIALIZE_FLAG | Hooks.BEFORE_ADD_LIQUIDITY_FLAG | Hooks.BEFORE_REMOVE_LIQUIDITY_FLAG)
                ^ (0x6666 << 144)
        );
        deployCodeTo("Headwind.sol:Headwind", abi.encode(poolManager, curator, LOWER, UPPER, NOTICE, WINDOW), flags);
        PoolKey memory key = PoolKey(currency0, currency1, 3000, 60, IHooks(flags));

        vm.prank(alice);
        vm.expectRevert(); // NotCurator, wrapped by the PoolManager
        poolManager.initialize(key, Constants.SQRT_PRICE_1_1);

        vm.prank(curator);
        poolManager.initialize(key, Constants.SQRT_PRICE_1_1);
        (,,,, IHooks hooks) = Headwind(payable(flags)).poolKey();
        assertEq(address(hooks), flags);
    }

    // ---------------------------------------------------------------
    // Withdrawals
    // ---------------------------------------------------------------

    function test_WithdrawReturnsDeposit() public {
        (uint256 a0Start, uint256 a1Start) = _balances(alice);
        _deposit(alice, 100e18);
        _withdrawAll(alice);
        (uint256 a0End, uint256 a1End) = _balances(alice);

        // Only rounding dust (a few wei) may be lost.
        assertApproxEqAbs(a0End, a0Start, 2);
        assertApproxEqAbs(a1End, a1Start, 2);
        assertEq(hook.totalShares(), 0);
        assertEq(hook.getPositionLiquidity(), 0);
    }

    function test_RevertWhen_WithdrawingMoreThanOwned() public {
        _deposit(alice, 100e18);
        vm.prank(bob);
        vm.expectRevert(Headwind.InsufficientShares.selector);
        hook.withdraw(1, 0, 0, block.timestamp);
    }

    // ---------------------------------------------------------------
    // Announced range changes
    // ---------------------------------------------------------------

    function test_RevertWhen_NonCuratorAnnounces() public {
        vm.prank(alice);
        vm.expectRevert(Headwind.NotCurator.selector);
        hook.announceRangeChange(-1200, 1200, TickMath.MIN_SQRT_PRICE, TickMath.MAX_SQRT_PRICE);
    }

    function test_RevertWhen_AnnouncingInvalidRange() public {
        vm.startPrank(curator);
        vm.expectRevert(Headwind.InvalidRange.selector);
        hook.announceRangeChange(1200, -1200, TickMath.MIN_SQRT_PRICE, TickMath.MAX_SQRT_PRICE); // inverted
        vm.expectRevert(Headwind.InvalidRange.selector);
        hook.announceRangeChange(-1210, 1200, TickMath.MIN_SQRT_PRICE, TickMath.MAX_SQRT_PRICE); // not on tick spacing
        vm.expectRevert(Headwind.InvalidRange.selector);
        hook.announceRangeChange(LOWER, UPPER, TickMath.MIN_SQRT_PRICE, TickMath.MAX_SQRT_PRICE); // same as current
        vm.stopPrank();
    }

    function test_AnnounceRecordsPendingChange() public {
        vm.prank(curator);
        hook.announceRangeChange(-1200, 1200, TickMath.MIN_SQRT_PRICE, TickMath.MAX_SQRT_PRICE);

        (int24 lower, int24 upper, uint64 executableAt, uint64 expiresAt,,) = hook.pending();
        assertEq(lower, -1200);
        assertEq(upper, 1200);
        assertEq(executableAt, block.timestamp + NOTICE);
        assertEq(expiresAt, block.timestamp + NOTICE + WINDOW);
    }

    function test_RevertWhen_ExecutingDuringNoticePeriod() public {
        _deposit(alice, 100e18);
        vm.prank(curator);
        hook.announceRangeChange(-1200, 1200, TickMath.MIN_SQRT_PRICE, TickMath.MAX_SQRT_PRICE);

        vm.warp(block.timestamp + NOTICE - 1);
        vm.prank(curator);
        vm.expectRevert(abi.encodeWithSelector(Headwind.NoticePeriodActive.selector, block.timestamp + 1));
        hook.executeRangeChange();
    }

    function test_RevertWhen_ExecutingAfterExpiry() public {
        _deposit(alice, 100e18);
        vm.prank(curator);
        hook.announceRangeChange(-1200, 1200, TickMath.MIN_SQRT_PRICE, TickMath.MAX_SQRT_PRICE);
        uint256 expiresAt = block.timestamp + NOTICE + WINDOW;

        vm.warp(expiresAt + 1);
        vm.prank(curator);
        vm.expectRevert(abi.encodeWithSelector(Headwind.ChangeExpired.selector, expiresAt));
        hook.executeRangeChange();
    }

    function test_RevertWhen_NonCuratorExecutes() public {
        vm.prank(curator);
        hook.announceRangeChange(-1200, 1200, TickMath.MIN_SQRT_PRICE, TickMath.MAX_SQRT_PRICE);
        vm.warp(block.timestamp + NOTICE);

        vm.prank(alice);
        vm.expectRevert(Headwind.NotCurator.selector);
        hook.executeRangeChange();
    }

    function test_AnnounceRecordsPriceBounds() public {
        uint160 minP = TickMath.getSqrtPriceAtTick(-60);
        uint160 maxP = TickMath.getSqrtPriceAtTick(60);
        vm.prank(curator);
        hook.announceRangeChange(-1200, 1200, minP, maxP);

        (,,,, uint160 minStored, uint160 maxStored) = hook.pending();
        assertEq(minStored, minP);
        assertEq(maxStored, maxP);
    }

    function test_RevertWhen_AnnouncingInvalidPriceBounds() public {
        vm.startPrank(curator);
        vm.expectRevert(Headwind.InvalidPriceBounds.selector);
        hook.announceRangeChange(-1200, 1200, Constants.SQRT_PRICE_1_1, Constants.SQRT_PRICE_1_1); // empty
        vm.expectRevert(Headwind.InvalidPriceBounds.selector);
        hook.announceRangeChange(-1200, 1200, Constants.SQRT_PRICE_2_1, Constants.SQRT_PRICE_1_1); // inverted
        vm.expectRevert(Headwind.InvalidPriceBounds.selector);
        hook.announceRangeChange(-1200, 1200, TickMath.MIN_SQRT_PRICE - 1, Constants.SQRT_PRICE_1_1);
        vm.stopPrank();
    }

    function test_RevertWhen_PriceOutsideExecutionBounds() public {
        _deposit(alice, 100e18);
        uint160 above = Constants.SQRT_PRICE_1_1 + 1;
        vm.prank(curator);
        hook.announceRangeChange(-1200, 1200, above, TickMath.MAX_SQRT_PRICE);
        vm.warp(block.timestamp + NOTICE);

        vm.prank(curator);
        vm.expectRevert(abi.encodeWithSelector(Headwind.PriceOutOfBounds.selector, Constants.SQRT_PRICE_1_1));
        hook.executeRangeChange();
    }

    /// The bounds are fixed at announce time, so pushing the price before executing doesn't get the
    /// rebalance through at a worse price than LPs were shown.
    function test_RevertWhen_PriceMovedOutsideAnnouncedBounds() public {
        _deposit(alice, 100e18);
        vm.prank(curator);
        hook.announceRangeChange(-1200, 1200, TickMath.getSqrtPriceAtTick(-60), TickMath.getSqrtPriceAtTick(60));
        vm.warp(block.timestamp + NOTICE);

        _swap(true, 10e18); // push the price down, out of the announced bounds
        (uint160 sqrtPriceX96,,,) = poolManager.getSlot0(poolId);
        assertLt(sqrtPriceX96, TickMath.getSqrtPriceAtTick(-60));

        vm.prank(curator);
        vm.expectRevert(abi.encodeWithSelector(Headwind.PriceOutOfBounds.selector, sqrtPriceX96));
        hook.executeRangeChange();
    }

    /// A move that would leave shares with no liquidity behind them reverts, so deposits never get stuck.
    function test_RevertWhen_RebalanceLeavesNoLiquidity() public {
        _deposit(alice, 1); // dust: removing it returns 0 of each token
        vm.prank(curator);
        hook.announceRangeChange(-1200, 1200, TickMath.MIN_SQRT_PRICE, TickMath.MAX_SQRT_PRICE);
        vm.warp(block.timestamp + NOTICE);

        vm.prank(curator);
        vm.expectRevert(Headwind.EmptyRange.selector);
        hook.executeRangeChange();

        // Nothing moved; the position and the pending change are intact.
        assertEq(hook.tickLower(), LOWER);
        assertEq(hook.getPositionLiquidity(), 1);
        (,, uint64 executableAt,,,) = hook.pending();
        assertGt(executableAt, 0);
    }

    function test_CancelRemovesPendingChange() public {
        vm.startPrank(curator);
        hook.announceRangeChange(-1200, 1200, TickMath.MIN_SQRT_PRICE, TickMath.MAX_SQRT_PRICE);
        hook.cancelRangeChange();
        vm.stopPrank();

        (,, uint64 executableAt,,,) = hook.pending();
        assertEq(executableAt, 0);

        vm.warp(block.timestamp + NOTICE);
        vm.prank(curator);
        vm.expectRevert(Headwind.NoPendingChange.selector);
        hook.executeRangeChange();
    }

    function test_ExecuteMovesLiquidityToNewRange() public {
        _deposit(alice, 100e18);
        vm.prank(curator);
        hook.announceRangeChange(-1200, 1200, TickMath.MIN_SQRT_PRICE, TickMath.MAX_SQRT_PRICE);
        vm.warp(block.timestamp + NOTICE);
        _execute();

        assertEq(hook.tickLower(), -1200);
        assertEq(hook.tickUpper(), 1200);
        assertEq(_positionLiquidity(LOWER, UPPER), 0);
        // Wider range, same tokens: less liquidity per tick, but still active.
        assertGt(_positionLiquidity(-1200, 1200), 0);
        assertEq(hook.getPositionLiquidity(), _positionLiquidity(-1200, 1200));
        assertEq(hook.sharesOf(alice), 100e18);

        (,, uint64 executableAt,,,) = hook.pending();
        assertEq(executableAt, 0);
    }

    /// The core promise: an LP who disagrees can leave during the notice period and is not affected.
    function test_LPCanExitDuringNoticePeriod() public {
        _deposit(alice, 100e18);
        (uint256 b0Start, uint256 b1Start) = _balances(bob);
        _deposit(bob, 100e18);

        vm.prank(curator);
        hook.announceRangeChange(0, 1200, TickMath.MIN_SQRT_PRICE, TickMath.MAX_SQRT_PRICE);

        vm.warp(block.timestamp + 1 hours);
        _withdrawAll(bob);
        (uint256 b0End, uint256 b1End) = _balances(bob);
        assertApproxEqAbs(b0End, b0Start, 2);
        assertApproxEqAbs(b1End, b1Start, 2);

        vm.warp(block.timestamp + NOTICE);
        _execute();

        // Bob is gone and untouched; only Alice's liquidity moved.
        assertEq(hook.sharesOf(bob), 0);
        assertEq(hook.totalShares(), hook.sharesOf(alice));
        assertGt(hook.getPositionLiquidity(), 0);
    }

    /// Moving to a range that can't hold all the tokens leaves some over. They go to the LPs, not the hook.
    function test_RebalanceLeftoversAreReturnedToLPs() public {
        (uint256 a0Start, uint256 a1Start) = _balances(alice);
        _deposit(alice, 100e18);

        // At tick 0, a [0, 1200] range only holds token0, so all token1 is left over.
        vm.prank(curator);
        hook.announceRangeChange(0, 1200, TickMath.MIN_SQRT_PRICE, TickMath.MAX_SQRT_PRICE);
        vm.warp(block.timestamp + NOTICE);
        _execute();

        (, uint256 owed1) = hook.owed(alice);
        assertGt(owed1, 0);

        _withdrawAll(alice);
        (uint256 a0End, uint256 a1End) = _balances(alice);
        assertApproxEqAbs(a0End, a0Start, 5);
        assertApproxEqAbs(a1End, a1Start, 5);

        // Nothing meaningful stuck in the hook.
        assertLe(currency0.balanceOf(address(hook)), 5);
        assertLe(currency1.balanceOf(address(hook)), 5);
    }

    // ---------------------------------------------------------------
    // Fees
    // ---------------------------------------------------------------

    function test_SwapFeesSplitProRata() public {
        _deposit(alice, 100e18);
        _deposit(bob, 300e18);

        _swap(true, 10e18);
        _swap(false, 10e18);

        vm.prank(alice);
        (uint256 alice0, uint256 alice1) = hook.collect();
        vm.prank(bob);
        (uint256 bob0, uint256 bob1) = hook.collect();

        assertGt(alice0, 0);
        assertGt(alice1, 0);
        assertApproxEqAbs(bob0, alice0 * 3, 3);
        assertApproxEqAbs(bob1, alice1 * 3, 3);
    }

    function test_LateDepositorDoesNotEarnEarlierFees() public {
        _deposit(alice, 100e18);
        _swap(true, 10e18);

        _deposit(bob, 100e18);

        vm.prank(bob);
        (uint256 bob0, uint256 bob1) = hook.collect();
        assertEq(bob0, 0);
        assertEq(bob1, 0);

        vm.prank(alice);
        (uint256 alice0,) = hook.collect();
        assertGt(alice0, 0);
    }

    function test_WithdrawPaysOutstandingFees() public {
        _deposit(alice, 100e18);
        _swap(true, 10e18);

        (uint256 a0Before,) = _balances(alice);
        (uint256 amount0,) = _withdrawAll(alice);
        (uint256 a0After,) = _balances(alice);

        // Alice received more token0 than the principal alone: the fees came with it.
        assertGt(a0After - a0Before, amount0);
    }
}

/// Same hook on an ETH / token pool (currency0 = native ETH).
contract HeadwindNativeTest is BaseTest {
    uint64 constant NOTICE = 2 days;
    uint64 constant WINDOW = 1 days;
    int24 constant LOWER = -600;
    int24 constant UPPER = 600;
    uint256 constant MAX = type(uint256).max;

    Currency eth = Currency.wrap(address(0));
    Currency token;
    PoolKey poolKey;
    Headwind hook;

    address curator = makeAddr("curator");
    address alice = makeAddr("alice");
    address bob = makeAddr("bob");

    function setUp() public {
        deployArtifactsAndLabel();
        token = Currency.wrap(address(deployToken()));

        address flags = address(
            uint160(Hooks.BEFORE_INITIALIZE_FLAG | Hooks.BEFORE_ADD_LIQUIDITY_FLAG | Hooks.BEFORE_REMOVE_LIQUIDITY_FLAG)
                ^ (0x5555 << 144)
        );
        deployCodeTo(
            "Headwind.sol:Headwind", abi.encode(poolManager, curator, LOWER, UPPER, NOTICE, WINDOW), flags
        );
        hook = Headwind(payable(flags));

        poolKey = PoolKey(eth, token, 3000, 60, IHooks(hook));
        vm.prank(curator);
        poolManager.initialize(poolKey, Constants.SQRT_PRICE_1_1);

        vm.deal(address(this), 1_000 ether);
        for (uint256 i; i < 2; i++) {
            address who = i == 0 ? alice : bob;
            vm.deal(who, 1_000 ether);
            MockERC20(Currency.unwrap(token)).mint(who, 1_000 ether);
            vm.prank(who);
            MockERC20(Currency.unwrap(token)).approve(address(hook), MAX);
        }
    }

    function _deposit(address who, uint128 liquidity, uint256 value) internal returns (uint256 shares) {
        vm.prank(who);
        shares = hook.deposit{value: value}(liquidity, MAX, MAX, block.timestamp);
    }

    function _withdrawAll(address who) internal {
        uint256 shares = hook.sharesOf(who);
        vm.prank(who);
        hook.withdraw(shares, 0, 0, block.timestamp);
    }

    function _swap(bool zeroForOne, uint256 amountIn) internal {
        swapRouter.swapExactTokensForTokens{value: zeroForOne ? amountIn : 0}({
            amountIn: amountIn,
            amountOutMin: 0,
            zeroForOne: zeroForOne,
            poolKey: poolKey,
            hookData: Constants.ZERO_BYTES,
            receiver: address(this),
            deadline: block.timestamp + 1
        });
    }

    function test_DepositWithEthRefundsExcess() public {
        uint256 ethBefore = alice.balance;
        _deposit(alice, 10e18, 100 ether);

        uint256 spent = ethBefore - alice.balance;
        assertGt(spent, 0);
        assertLt(spent, 100 ether); // excess came back
        assertEq(hook.getPositionLiquidity(), 10e18);
        assertEq(address(hook).balance, 0); // the hook keeps nothing
    }

    function test_RevertWhen_EthValueTooLow() public {
        vm.prank(alice);
        vm.expectRevert(Headwind.InvalidNativeValue.selector);
        hook.deposit{value: 1}(10e18, MAX, MAX, block.timestamp);
    }

    /// A depositor who underpays must not be able to use ETH the hook is holding for other LPs.
    function test_RevertWhen_UnderpayingWhileHookHoldsOwedEth() public {
        _deposit(alice, 10e18, 100 ether);
        _swap(true, 1 ether); // ETH fees accrue to the position
        _deposit(bob, 1e15, 1 ether); // this deposit pulls those fees into the hook, owed to Alice
        assertGt(address(hook).balance, 0);

        vm.prank(bob);
        vm.expectRevert(Headwind.InvalidNativeValue.selector);
        hook.deposit{value: 0}(1e12, MAX, MAX, block.timestamp);
    }

    function test_RevertWhen_SendingEthDirectly() public {
        vm.prank(alice);
        (bool ok,) = address(hook).call{value: 1 ether}("");
        assertFalse(ok);
    }

    function test_EthRoundTripWithFeesAndRebalance() public {
        uint256 ethStart = alice.balance;
        uint256 tokenStart = token.balanceOf(alice);
        _deposit(alice, 10e18, 100 ether);

        _swap(true, 1 ether);
        _swap(false, 1 ether);

        vm.prank(curator);
        hook.announceRangeChange(0, 1200, TickMath.MIN_SQRT_PRICE, TickMath.MAX_SQRT_PRICE);
        vm.warp(block.timestamp + NOTICE);
        vm.prank(curator);
        hook.executeRangeChange();

        _withdrawAll(alice);

        // Alice gets back her deposit plus fees, in ETH and the token, and the hook is empty.
        assertGe(alice.balance + token.balanceOf(alice), ethStart + tokenStart);
        assertLe(address(hook).balance, 5);
        assertLe(token.balanceOf(address(hook)), 5);
    }

    /// The test contract is the swapper and receives ETH from oneForZero swaps.
    receive() external payable {}
}
