# Headwind

**A Uniswap v4 hook for curated liquidity where the curator can never surprise you.**

A curator manages a pool's liquidity range on behalf of LPs, but every range change has to be announced
on-chain and only takes effect after a waiting period. During that window, any LP who disagrees can
withdraw their share before the change happens.

Built solo for the Uniswap Hook Incubator (UHI11) Hookathon.
Theme: **Active Management & Curated Liquidity**.

## The problem

Concentrated liquidity pays well when the range is right and badly when it isn't, so most LPs hand range
management to a manager or vault. They also hand over control: the manager can move everyone's liquidity
to a new range at any moment, at any price, with no warning. LPs find out after the fact, and their only
protection is trust.

## How Headwind works

The hook owns a single liquidity position in its pool. LPs deposit through the hook and receive shares.

```
announce ──── notice period (e.g. 2 days) ──── execution window (e.g. 1 day) ──── expired
   │                    │                                │
 curator          LPs can see the change              curator can execute,
 commits to:      and withdraw if they                only if the price is within
 new range +      disagree                            the announced bounds
 price bounds
```

1. **Announce.** The curator calls `announceRangeChange(newLower, newUpper, minSqrtPrice, maxSqrtPrice)`.
   The new range and the acceptable price window are both public and fixed from that moment.
2. **Notice period.** Nothing can be executed yet. Withdrawals are never blocked, so LPs who don't like
   the change leave with their share of the position plus fees earned so far.
3. **Execute.** After the notice period and before the window expires, the curator can call
   `executeRangeChange()`. It reverts if the pool price is outside the announced bounds, so nobody (including
   the curator) can push the price around and rebalance into it.
4. **Leftovers go to LPs.** Moving to a new range can leave tokens that don't fit (e.g. a one-sided range).
   Those tokens, and all swap fees, are distributed to shareholders pro-rata and can be claimed with `collect()`.

### Guarantees

- **No bypass.** `beforeAddLiquidity` / `beforeRemoveLiquidity` revert for anyone but the hook, so all
  liquidity goes through the share accounting.
- **Real notice, always.** The notice period is fixed at deployment and can never be shorter than
  1 hour (`MIN_NOTICE_PERIOD`), so no deployment can call itself Headwind while giving LPs no time to react.
- **No surprise moves.** A range change can only take effect after its notice period, within its window,
  and at a price inside bounds committed in advance.
- **Exit is always open.** `withdraw` works at any time, including while a change is pending.
- **Fair fees.** Fees accrue to shares through a per-share accumulator; a late depositor never earns fees
  that were made before they joined. Rounding remainders are carried forward, not lost.
- **Solvent.** A rebalance never spends tokens owed to LPs; if it would, it reverts.
- **No hijacking.** Only the curator can initialize the hook's pool, and a hook serves exactly one pool.
- Native ETH is supported as `currency0`.

## Interface

| Who     | Function | What it does |
|---------|----------|--------------|
| LP      | `deposit(liquidity, amount0Max, amount1Max, deadline)` | Add liquidity at the current range, receive shares |
| LP      | `withdraw(shares, amount0Min, amount1Min, deadline)` | Burn shares, get your slice of the position plus anything owed |
| LP      | `collect()` | Claim your share of fees and rebalance leftovers |
| Curator | `announceRangeChange(lower, upper, minSqrtPrice, maxSqrtPrice)` | Start the notice period for a new range |
| Curator | `cancelRangeChange()` | Drop a pending change |
| Curator | `executeRangeChange()` | Move the position, once the notice period is over |
| Anyone  | `pending()`, `tickLower()`, `tickUpper()`, `owed(lp)`, `sharesOf(lp)` | Read state |

## Try it in the browser

```bash
./frontend/run.sh        # then open http://localhost:5173
```

This starts a local chain (anvil), deploys Uniswap v4, two test tokens and Headwind, and serves a small web app.
Switch between four demo accounts (Curator, Alice, Bob, Trader) to deposit, swap, announce a range change,
watch the notice-period countdown, exit early as an LP, and execute after the wait. A "skip time" control
moves the local chain's clock past the notice period (6 hours in the local demo). Requires Foundry and Python 3; no wallet needed.

## See it run in the terminal

A narrated walkthrough: two LPs deposit, traders swap, the curator announces a move, tries to skip the
wait and fails, one LP exits during the notice period, and the change goes through for the LP who stayed.

```bash
forge test --match-contract HeadwindDemo -vv
```

## Tests

```bash
forge install
forge test
```

- `test/Headwind.t.sol`: unit tests for deposits, the liquidity gate, the announce/execute lifecycle,
  price bounds, exits during the notice period, rebalance leftovers, fee splitting and native ETH.
- `test/HeadwindInvariant.t.sol`: a stateful fuzz test that runs random sequences of deposits,
  withdrawals, swaps, announcements, executions, collects and time jumps, checking that shares sum to
  the total, shares are always backed by liquidity, the hook can always pay what it owes, and the range
  stays valid. At the end of every run, every LP withdraws and only rounding dust is left.
- `test/HeadwindDemo.t.sol`: the narrated terminal walkthrough above.

## Deploying locally

```bash
anvil
forge script script/00_DeployHook.s.sol --rpc-url http://localhost:8545 --private-key <key> --broadcast
```

Set the hook address in `script/base/BaseScript.sol`, then run `01_CreatePoolAndAddLiquidity.s.sol` with the same
key: the deployer is the curator, and only the curator can initialize the pool.

## Design choices and limits

- **One pool, one position per hook.** Keeps share accounting simple and auditable.
- **One trusted curator.** Headwind doesn't make the curator's decisions good; it makes them visible
  in advance and gives every LP time to leave.
- **Headwind trades speed for safety.** While a move is pending, an out-of-range position earns no fees,
  and if the price leaves the announced bounds the curator must announce again and wait again. That cost is
  worth paying where trust matters more than speed: stable or slow-moving pairs, and LPs who don't know
  the curator. It is a poor fit for volatile pairs that need fast rebalancing.
- **The notice period is set per deployment** (minimum 1 hour) and can't be changed afterwards. LPs should
  check `noticePeriod()` before depositing.
- **Future work:** skip the notice for lower-risk moves (e.g. widening around the current price), check
  execution against a time-weighted price instead of fixed bounds, and scale the notice to the size of the move.
- **A rebalance can fail by design.** If the price has left the old range and the position's tokens can't
  provide liquidity in the new one, `executeRangeChange` reverts with `EmptyRange`; the curator announces
  a different range, and LPs keep their position.

## Partner integrations

None.

## Credits

- Project scaffold: [uniswapfoundation/v4-template](https://github.com/uniswapfoundation/v4-template)
- Hook base: [OpenZeppelin uniswap-hooks](https://github.com/OpenZeppelin/uniswap-hooks)
- Uniswap Hook Incubator curriculum by Atrium Academy
