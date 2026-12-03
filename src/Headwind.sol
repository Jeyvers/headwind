// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {BaseHook} from "@openzeppelin/uniswap-hooks/src/base/BaseHook.sol";
import {CurrencySettler} from "@openzeppelin/uniswap-hooks/src/utils/CurrencySettler.sol";

import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IUnlockCallback} from "@uniswap/v4-core/src/interfaces/callback/IUnlockCallback.sol";
import {ModifyLiquidityParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency, CurrencyLibrary} from "@uniswap/v4-core/src/types/Currency.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {SafeCast} from "@uniswap/v4-core/src/libraries/SafeCast.sol";
import {LiquidityAmounts} from "@uniswap/v4-periphery/src/libraries/LiquidityAmounts.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

/// @title Headwind
/// @notice Curated liquidity where the curator can never surprise you.
/// @dev The hook owns a single liquidity position on its pool. LPs deposit and withdraw through the hook
/// and receive internal shares. A curator manages the position's price range, but every range change must
/// be announced on-chain and can only be executed after `noticePeriod` has passed, within `executionWindow`.
/// Withdrawals are never blocked, so any LP who disagrees with an announced change can exit before it lands.
///
/// Swap fees, and any tokens left over when the position is moved to a new range, are distributed to
/// shareholders pro-rata through a per-share accumulator and can be claimed with `collect` (or on withdraw).
///
/// One pool per hook deployment. Native ETH is supported as currency0: send it as `msg.value` on `deposit`.
contract Headwind is BaseHook, IUnlockCallback, ReentrancyGuard {
    using StateLibrary for IPoolManager;
    using CurrencySettler for Currency;
    using CurrencyLibrary for Currency;
    using SafeCast for uint256;

    // ---------------------------------------------------------------
    // Errors
    // ---------------------------------------------------------------

    error NotCurator();
    error InvalidRange();
    error InvalidConfig();
    error NoticePeriodTooShort(uint64 minimum);
    error PoolAlreadyInitialized();
    error InvalidNativeValue();
    error OnlyPoolManagerCanSendEth();
    error LiquidityOnlyViaHook();
    error DeadlinePassed();
    error ZeroAmount();
    error InsufficientShares();
    error NoActiveLiquidity();
    error SlippageExceeded();
    error NoPendingChange();
    error NoticePeriodActive(uint256 executableAt);
    error ChangeExpired(uint256 expiredAt);
    error PriceOutOfBounds(uint160 sqrtPriceX96);
    error InvalidPriceBounds();
    error EmptyRange();
    error RebalanceShortfall();

    // ---------------------------------------------------------------
    // Events
    // ---------------------------------------------------------------

    event Deposit(address indexed lp, uint256 shares, uint128 liquidity, uint256 amount0, uint256 amount1);
    event Withdraw(address indexed lp, uint256 shares, uint128 liquidity, uint256 amount0, uint256 amount1);
    event Collect(address indexed lp, uint256 amount0, uint256 amount1);
    event RangeChangeAnnounced(
        int24 tickLower,
        int24 tickUpper,
        uint160 minSqrtPriceX96,
        uint160 maxSqrtPriceX96,
        uint64 executableAt,
        uint64 expiresAt
    );
    event RangeChangeCancelled(int24 tickLower, int24 tickUpper);
    event RangeChangeExecuted(
        int24 oldTickLower, int24 oldTickUpper, int24 newTickLower, int24 newTickUpper, uint128 newLiquidity
    );

    // ---------------------------------------------------------------
    // Types
    // ---------------------------------------------------------------

    struct PendingRange {
        int24 tickLower;
        int24 tickUpper;
        uint64 executableAt; // earliest timestamp the change can be executed
        uint64 expiresAt; // latest timestamp the change can be executed
        uint160 minSqrtPriceX96; // pool price must be within these bounds at execution
        uint160 maxSqrtPriceX96;
    }

    enum Action {
        Deposit,
        Withdraw,
        Collect,
        Rebalance
    }

    struct CallbackData {
        Action action;
        address lp;
        uint256 ethValue; // msg.value sent with a deposit
        uint128 liquidity;
        int24 newTickLower;
        int24 newTickUpper;
    }

    // ---------------------------------------------------------------
    // Config
    // ---------------------------------------------------------------

    uint256 internal constant Q128 = 1 << 128;

    /// @notice The shortest notice period any deployment may use. Without a floor, a deployer could set the notice
    /// to a few seconds and the pool would offer LPs no real chance to exit while still looking like a Headwind pool.
    uint64 public constant MIN_NOTICE_PERIOD = 1 hours;

    /// @notice The address allowed to announce, cancel and execute range changes.
    address public immutable curator;
    /// @notice Minimum time between announcing a range change and executing it.
    uint64 public immutable noticePeriod;
    /// @notice How long after `noticePeriod` an announced change stays executable before it expires.
    uint64 public immutable executionWindow;

    // ---------------------------------------------------------------
    // State
    // ---------------------------------------------------------------

    /// @notice The single pool this hook manages. Set when the pool is initialized.
    PoolKey public poolKey;

    /// @notice The current range of the hook-owned position.
    int24 public tickLower;
    int24 public tickUpper;

    /// @notice The announced range change, if any (`executableAt == 0` means none).
    PendingRange public pending;

    uint256 public totalShares;
    mapping(address lp => uint256) public sharesOf;

    /// @dev Cumulative tokens distributed per share, Q128.128.
    uint256 public tokensPerShare0X128;
    uint256 public tokensPerShare1X128;

    mapping(address lp => uint256) internal checkpoint0X128;
    mapping(address lp => uint256) internal checkpoint1X128;
    mapping(address lp => uint256) internal owed0;
    mapping(address lp => uint256) internal owed1;

    /// @dev Tokens held by the hook but not yet credited to anyone: the rounding remainder of past
    /// distributions, carried into the next one so nothing is lost however large `totalShares` gets.
    uint256 public undistributed0;
    uint256 public undistributed1;

    modifier onlyCurator() {
        if (msg.sender != curator) revert NotCurator();
        _;
    }

    modifier beforeDeadline(uint256 deadline) {
        if (block.timestamp > deadline) revert DeadlinePassed();
        _;
    }

    constructor(
        IPoolManager _poolManager,
        address _curator,
        int24 _tickLower,
        int24 _tickUpper,
        uint64 _noticePeriod,
        uint64 _executionWindow
    ) BaseHook(_poolManager) {
        if (_curator == address(0) || _executionWindow == 0) revert InvalidConfig();
        if (_noticePeriod < MIN_NOTICE_PERIOD) revert NoticePeriodTooShort(MIN_NOTICE_PERIOD);
        if (_tickLower >= _tickUpper || _tickLower < TickMath.MIN_TICK || _tickUpper > TickMath.MAX_TICK) {
            revert InvalidRange();
        }
        curator = _curator;
        tickLower = _tickLower;
        tickUpper = _tickUpper;
        noticePeriod = _noticePeriod;
        executionWindow = _executionWindow;
    }

    function getHookPermissions() public pure override returns (Hooks.Permissions memory) {
        return Hooks.Permissions({
            beforeInitialize: true,
            afterInitialize: false,
            beforeAddLiquidity: true,
            afterAddLiquidity: false,
            beforeRemoveLiquidity: true,
            afterRemoveLiquidity: false,
            beforeSwap: false,
            afterSwap: false,
            beforeDonate: false,
            afterDonate: false,
            beforeSwapReturnDelta: false,
            afterSwapReturnDelta: false,
            afterAddLiquidityReturnDelta: false,
            afterRemoveLiquidityReturnDelta: false
        });
    }

    /// @dev The hook receives ETH when it takes native currency from the PoolManager (fees, leftovers).
    receive() external payable {
        if (msg.sender != address(poolManager)) revert OnlyPoolManagerCanSendEth();
    }

    // ---------------------------------------------------------------
    // Hook callbacks
    // ---------------------------------------------------------------

    /// @dev Only the curator can create the pool. Deploying the hook and initializing the pool are separate
    /// transactions, so otherwise anyone could front-run and bind the hook to a pool of their choosing.
    function _beforeInitialize(address sender, PoolKey calldata key, uint160) internal override returns (bytes4) {
        if (sender != curator) revert NotCurator();
        if (address(poolKey.hooks) != address(0)) revert PoolAlreadyInitialized();
        _validateRange(tickLower, tickUpper, key.tickSpacing);
        poolKey = key;
        return BaseHook.beforeInitialize.selector;
    }

    /// @dev Liquidity can only be managed through the hook. The PoolManager skips hook callbacks when the
    /// hook itself is the caller, so this only blocks outside positions.
    function _beforeAddLiquidity(address, PoolKey calldata, ModifyLiquidityParams calldata, bytes calldata)
        internal
        pure
        override
        returns (bytes4)
    {
        revert LiquidityOnlyViaHook();
    }

    function _beforeRemoveLiquidity(address, PoolKey calldata, ModifyLiquidityParams calldata, bytes calldata)
        internal
        pure
        override
        returns (bytes4)
    {
        revert LiquidityOnlyViaHook();
    }

    // ---------------------------------------------------------------
    // LP actions
    // ---------------------------------------------------------------

    /// @notice Add `liquidity` to the curated position at the current range.
    /// @dev The caller must approve this contract for each ERC-20 token. If currency0 is native ETH, send at
    /// least the required amount (up to `amount0Max`) as `msg.value`; any excess is refunded.
    function deposit(uint128 liquidity, uint256 amount0Max, uint256 amount1Max, uint256 deadline)
        external
        payable
        nonReentrant
        beforeDeadline(deadline)
        returns (uint256 shares)
    {
        if (liquidity == 0) revert ZeroAmount();
        bool isNative = poolKey.currency0.isAddressZero();
        if (!isNative && msg.value > 0) revert InvalidNativeValue();

        uint128 positionLiquidity = getPositionLiquidity();
        uint256 supply = totalShares;
        if (supply == 0) {
            shares = liquidity;
        } else {
            if (positionLiquidity == 0) revert NoActiveLiquidity();
            shares = FullMath.mulDiv(liquidity, supply, positionLiquidity);
        }
        if (shares == 0) revert ZeroAmount();

        (uint256 amount0, uint256 amount1, uint256 fees0, uint256 fees1) =
            _unlock(CallbackData(Action.Deposit, msg.sender, msg.value, liquidity, 0, 0));
        if (amount0 > amount0Max || amount1 > amount1Max) revert SlippageExceeded();

        // Fees earned before this deposit belong to the existing shareholders.
        _distribute(fees0, fees1);
        _checkpoint(msg.sender);
        sharesOf[msg.sender] += shares;
        totalShares = supply + shares;

        emit Deposit(msg.sender, shares, liquidity, amount0, amount1);

        if (isNative && msg.value > amount0) poolKey.currency0.transfer(msg.sender, msg.value - amount0);
    }

    /// @notice Burn `shares` and receive the matching slice of the position, plus everything owed to you.
    /// @dev Never blocked, including while a range change is pending.
    function withdraw(uint256 shares, uint256 amount0Min, uint256 amount1Min, uint256 deadline)
        external
        nonReentrant
        beforeDeadline(deadline)
        returns (uint256 amount0, uint256 amount1)
    {
        if (shares == 0) revert ZeroAmount();
        if (shares > sharesOf[msg.sender]) revert InsufficientShares();

        uint256 supply = totalShares;
        uint128 liquidity = FullMath.mulDiv(shares, getPositionLiquidity(), supply).toUint128();

        uint256 fees0;
        uint256 fees1;
        if (liquidity > 0) {
            (amount0, amount1, fees0, fees1) = _unlock(CallbackData(Action.Withdraw, msg.sender, 0, liquidity, 0, 0));
        }
        if (amount0 < amount0Min || amount1 < amount1Min) revert SlippageExceeded();

        _distribute(fees0, fees1);
        _checkpoint(msg.sender);
        sharesOf[msg.sender] -= shares;
        totalShares = supply - shares;

        emit Withdraw(msg.sender, shares, liquidity, amount0, amount1);
        _payOwed(msg.sender);
    }

    /// @notice Claim your share of swap fees and rebalance leftovers.
    function collect() external nonReentrant returns (uint256 amount0, uint256 amount1) {
        if (getPositionLiquidity() > 0) {
            (,, uint256 fees0, uint256 fees1) = _unlock(CallbackData(Action.Collect, msg.sender, 0, 0, 0, 0));
            _distribute(fees0, fees1);
        }
        _checkpoint(msg.sender);
        return _payOwed(msg.sender);
    }

    // ---------------------------------------------------------------
    // Curator actions
    // ---------------------------------------------------------------

    /// @notice Announce a new range. It becomes executable after `noticePeriod` and expires `executionWindow`
    /// later. A new announcement replaces any pending one and restarts the notice period.
    /// @param minSqrtPriceX96 / maxSqrtPriceX96 The pool price must be within these bounds when the change is
    /// executed. They are committed up front so LPs know the worst price the rebalance can happen at, which
    /// stops anyone (including the curator) from moving the price and rebalancing into it.
    function announceRangeChange(
        int24 newTickLower,
        int24 newTickUpper,
        uint160 minSqrtPriceX96,
        uint160 maxSqrtPriceX96
    ) external onlyCurator {
        _validateRange(newTickLower, newTickUpper, poolKey.tickSpacing);
        if (newTickLower == tickLower && newTickUpper == tickUpper) revert InvalidRange();
        if (
            minSqrtPriceX96 >= maxSqrtPriceX96 || minSqrtPriceX96 < TickMath.MIN_SQRT_PRICE
                || maxSqrtPriceX96 > TickMath.MAX_SQRT_PRICE
        ) revert InvalidPriceBounds();

        uint64 executableAt = uint64(block.timestamp) + noticePeriod;
        uint64 expiresAt = executableAt + executionWindow;
        pending = PendingRange(newTickLower, newTickUpper, executableAt, expiresAt, minSqrtPriceX96, maxSqrtPriceX96);

        emit RangeChangeAnnounced(newTickLower, newTickUpper, minSqrtPriceX96, maxSqrtPriceX96, executableAt, expiresAt);
    }

    function cancelRangeChange() external onlyCurator {
        PendingRange memory p = pending;
        if (p.executableAt == 0) revert NoPendingChange();
        delete pending;
        emit RangeChangeCancelled(p.tickLower, p.tickUpper);
    }

    /// @notice Move the position to the announced range, if the pool price is within the announced bounds.
    /// @dev Reverts with `EmptyRange` if the position's tokens can't provide any liquidity in the new range
    /// (e.g. the price has left the old range and the new one needs the other token). The curator must then
    /// announce a different range; LPs keep their position and can still withdraw.
    function executeRangeChange() external onlyCurator nonReentrant {
        PendingRange memory p = pending;
        if (p.executableAt == 0) revert NoPendingChange();
        if (block.timestamp < p.executableAt) revert NoticePeriodActive(p.executableAt);
        if (block.timestamp > p.expiresAt) revert ChangeExpired(p.expiresAt);

        (uint160 sqrtPriceX96,,,) = poolManager.getSlot0(poolKey.toId());
        if (sqrtPriceX96 < p.minSqrtPriceX96 || sqrtPriceX96 > p.maxSqrtPriceX96) {
            revert PriceOutOfBounds(sqrtPriceX96);
        }

        delete pending;
        int24 oldTickLower = tickLower;
        int24 oldTickUpper = tickUpper;

        (uint256 leftover0, uint256 leftover1, uint256 newLiquidity,) =
            _unlock(CallbackData(Action.Rebalance, address(0), 0, 0, p.tickLower, p.tickUpper));

        tickLower = p.tickLower;
        tickUpper = p.tickUpper;
        // Fees and tokens that didn't fit the new range belong to the shareholders.
        _distribute(leftover0, leftover1);

        emit RangeChangeExecuted(oldTickLower, oldTickUpper, p.tickLower, p.tickUpper, uint128(newLiquidity));
    }

    // ---------------------------------------------------------------
    // Views
    // ---------------------------------------------------------------

    /// @notice Liquidity currently held by the hook's position.
    function getPositionLiquidity() public view returns (uint128 liquidity) {
        (liquidity,,) = poolManager.getPositionInfo(poolKey.toId(), address(this), tickLower, tickUpper, bytes32(0));
    }

    /// @notice Tokens already credited to `lp` and claimable via `collect`. Excludes fees not yet pulled from the pool.
    function owed(address lp) external view returns (uint256 amount0, uint256 amount1) {
        uint256 shares = sharesOf[lp];
        amount0 = owed0[lp] + FullMath.mulDiv(shares, tokensPerShare0X128 - checkpoint0X128[lp], Q128);
        amount1 = owed1[lp] + FullMath.mulDiv(shares, tokensPerShare1X128 - checkpoint1X128[lp], Q128);
    }

    /// @notice The most liquidity `amount0`/`amount1` can add to the current range at the current price.
    function getLiquidityForAmounts(uint256 amount0, uint256 amount1) external view returns (uint128) {
        (uint160 sqrtPriceX96,,,) = poolManager.getSlot0(poolKey.toId());
        return LiquidityAmounts.getLiquidityForAmounts(
            sqrtPriceX96, TickMath.getSqrtPriceAtTick(tickLower), TickMath.getSqrtPriceAtTick(tickUpper), amount0, amount1
        );
    }

    // ---------------------------------------------------------------
    // PoolManager interaction
    // ---------------------------------------------------------------

    function _unlock(CallbackData memory data) internal returns (uint256, uint256, uint256, uint256) {
        return abi.decode(poolManager.unlock(abi.encode(data)), (uint256, uint256, uint256, uint256));
    }

    /// @dev Return values depend on the action:
    /// Deposit/Withdraw/Collect: (principal0, principal1, fees0, fees1).
    /// Rebalance: (leftover0, leftover1, newLiquidity, 0), where leftovers include fees.
    function unlockCallback(bytes calldata rawData) external onlyPoolManager returns (bytes memory) {
        CallbackData memory data = abi.decode(rawData, (CallbackData));
        PoolKey memory key = poolKey;

        if (data.action == Action.Rebalance) return _rebalance(key, data.newTickLower, data.newTickUpper);

        int256 liquidityDelta;
        if (data.action == Action.Deposit) liquidityDelta = int256(uint256(data.liquidity));
        else if (data.action == Action.Withdraw) liquidityDelta = -int256(uint256(data.liquidity));

        (BalanceDelta callerDelta, BalanceDelta feesAccrued) = poolManager.modifyLiquidity(
            key, ModifyLiquidityParams(tickLower, tickUpper, liquidityDelta, bytes32(0)), ""
        );
        BalanceDelta principal = callerDelta - feesAccrued;

        uint256 principal0;
        uint256 principal1;
        if (data.action == Action.Deposit) {
            principal0 = uint256(uint128(-principal.amount0()));
            principal1 = uint256(uint128(-principal.amount1()));
            // For native ETH, CurrencySettler pays from the hook's balance, which also holds ETH owed to
            // other LPs. The depositor's own msg.value must cover the full amount.
            if (key.currency0.isAddressZero() && principal0 > data.ethValue) revert InvalidNativeValue();
            if (principal0 > 0) key.currency0.settle(poolManager, data.lp, principal0, false);
            if (principal1 > 0) key.currency1.settle(poolManager, data.lp, principal1, false);
        } else if (data.action == Action.Withdraw) {
            principal0 = uint256(uint128(principal.amount0()));
            principal1 = uint256(uint128(principal.amount1()));
            if (principal0 > 0) key.currency0.take(poolManager, data.lp, principal0, false);
            if (principal1 > 0) key.currency1.take(poolManager, data.lp, principal1, false);
        }

        // Fees are pulled into the hook and distributed to shareholders by the caller.
        uint256 fees0 = uint256(uint128(feesAccrued.amount0()));
        uint256 fees1 = uint256(uint128(feesAccrued.amount1()));
        if (fees0 > 0) key.currency0.take(poolManager, address(this), fees0, false);
        if (fees1 > 0) key.currency1.take(poolManager, address(this), fees1, false);

        return abi.encode(principal0, principal1, fees0, fees1);
    }

    function _rebalance(PoolKey memory key, int24 newTickLower, int24 newTickUpper) internal returns (bytes memory) {
        uint128 oldLiquidity = getPositionLiquidity();
        if (oldLiquidity == 0) return abi.encode(uint256(0), uint256(0), uint256(0), uint256(0));

        // 1. Pull everything (principal + fees) out of the old range. Credits stay with the PoolManager for now.
        (BalanceDelta removed,) = poolManager.modifyLiquidity(
            key, ModifyLiquidityParams(tickLower, tickUpper, -int256(uint256(oldLiquidity)), bytes32(0)), ""
        );

        // 2. Put as much as fits into the new range at the current price. The PoolManager rounds the amounts
        // it charges up, so size the position from slightly less than was removed; the margin goes back to
        // LPs as leftover and the hook never has to dip into tokens it owes them.
        (uint160 sqrtPriceX96,,,) = poolManager.getSlot0(key.toId());
        uint128 newLiquidity = LiquidityAmounts.getLiquidityForAmounts(
            sqrtPriceX96,
            TickMath.getSqrtPriceAtTick(newTickLower),
            TickMath.getSqrtPriceAtTick(newTickUpper),
            _lessMargin(uint256(uint128(removed.amount0()))),
            _lessMargin(uint256(uint128(removed.amount1())))
        );

        // Shares would exist with nothing behind them, which blocks deposits for good. Revert the whole move.
        if (newLiquidity == 0) revert EmptyRange();

        (BalanceDelta added,) = poolManager.modifyLiquidity(
            key, ModifyLiquidityParams(newTickLower, newTickUpper, int256(uint256(newLiquidity)), bytes32(0)), ""
        );
        BalanceDelta net = removed + added;

        // 3. Settle the difference. It's never negative thanks to the margin above.
        uint256 leftover0 = _settleNet(key.currency0, net.amount0());
        uint256 leftover1 = _settleNet(key.currency1, net.amount1());

        return abi.encode(leftover0, leftover1, uint256(newLiquidity), uint256(0));
    }

    uint256 internal constant ROUNDING_MARGIN = 2;

    function _lessMargin(uint256 amount) internal pure returns (uint256) {
        return amount > ROUNDING_MARGIN ? amount - ROUNDING_MARGIN : 0;
    }

    /// @dev Takes a positive balance as leftover. A negative one would have to be paid from tokens owed to
    /// LPs, so it reverts instead.
    function _settleNet(Currency currency, int128 amount) internal returns (uint256 leftover) {
        if (amount < 0) revert RebalanceShortfall();
        leftover = uint256(uint128(amount));
        if (leftover > 0) currency.take(poolManager, address(this), leftover, false);
    }

    // ---------------------------------------------------------------
    // Share accounting
    // ---------------------------------------------------------------

    /// @dev Credit tokens held by the hook to all current shareholders, pro-rata. Whatever rounding leaves
    /// over is carried to the next distribution rather than stranded in the hook.
    function _distribute(uint256 amount0, uint256 amount1) internal {
        uint256 supply = totalShares;
        uint256 total0 = undistributed0 + amount0;
        uint256 total1 = undistributed1 + amount1;
        if (supply == 0) {
            (undistributed0, undistributed1) = (total0, total1);
            return;
        }
        uint256 increment0 = FullMath.mulDiv(total0, Q128, supply);
        uint256 increment1 = FullMath.mulDiv(total1, Q128, supply);
        tokensPerShare0X128 += increment0;
        tokensPerShare1X128 += increment1;
        // Reserve what shareholders can claim, rounded up: a claim spans many increments, so the sum of
        // claims can exceed the sum of rounded-down increments. Carry the rest.
        undistributed0 = total0 - FullMath.mulDivRoundingUp(increment0, supply, Q128);
        undistributed1 = total1 - FullMath.mulDivRoundingUp(increment1, supply, Q128);
    }

    /// @dev Move everything `lp` has earned since their last checkpoint into `owed`. Must run before their
    /// share balance changes.
    function _checkpoint(address lp) internal {
        uint256 shares = sharesOf[lp];
        uint256 acc0 = tokensPerShare0X128;
        uint256 acc1 = tokensPerShare1X128;
        if (shares > 0) {
            owed0[lp] += FullMath.mulDiv(shares, acc0 - checkpoint0X128[lp], Q128);
            owed1[lp] += FullMath.mulDiv(shares, acc1 - checkpoint1X128[lp], Q128);
        }
        checkpoint0X128[lp] = acc0;
        checkpoint1X128[lp] = acc1;
    }

    function _payOwed(address lp) internal returns (uint256 amount0, uint256 amount1) {
        amount0 = owed0[lp];
        amount1 = owed1[lp];
        owed0[lp] = 0;
        owed1[lp] = 0;
        if (amount0 > 0) poolKey.currency0.transfer(lp, amount0);
        if (amount1 > 0) poolKey.currency1.transfer(lp, amount1);
        if (amount0 > 0 || amount1 > 0) emit Collect(lp, amount0, amount1);
    }

    function _validateRange(int24 lower, int24 upper, int24 tickSpacing) internal pure {
        if (
            lower >= upper || lower < TickMath.minUsableTick(tickSpacing) || upper > TickMath.maxUsableTick(tickSpacing)
                || lower % tickSpacing != 0 || upper % tickSpacing != 0
        ) revert InvalidRange();
    }
}
