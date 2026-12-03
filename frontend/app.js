import {
  createPublicClient, createWalletClient, createTestClient, http, parseAbi, parseUnits, formatUnits,
  encodeAbiParameters, keccak256, concat, pad, toHex, BaseError, ContractFunctionRevertedError,
} from "https://esm.sh/viem@2.21.55";
import { privateKeyToAccount } from "https://esm.sh/viem@2.21.55/accounts";
import { anvil } from "https://esm.sh/viem@2.21.55/chains";

// ---------------------------------------------------------------------------
// Setup
// ---------------------------------------------------------------------------

const RPC = "http://127.0.0.1:8545";
const transport = http(RPC);
const pub = createPublicClient({ chain: anvil, transport });
const test = createTestClient({ chain: anvil, mode: "anvil", transport });

// anvil's default dev keys: public, local-only.
const ACCOUNTS = [
  { id: "curator", name: "Curator", role: "The manager. Decides where the pot's money sits.", key: "0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80" },
  { id: "alice", name: "Alice", role: "Puts money in the pot, earns fees.", key: "0x59c6995e998f97a5a0044966f0945389dc9e86dae88c7a8412f4603b6b78690d" },
  { id: "bob", name: "Bob", role: "Also puts money in the pot.", key: "0x5de4111afa1a4b94908f83103eb1f1706367c2e68ca870fc3fb9a804cdab365a" },
  { id: "trader", name: "Trader", role: "Trades through the pool, paying fees to Alice and Bob.", key: "0x7c852118294e51e653712a81e05800f419141751be58f605c371e15141b007a6" },
].map((a) => ({ ...a, account: privateKeyToAccount(a.key) }));
const LPS = ACCOUNTS.filter((a) => a.id === "alice" || a.id === "bob");
const nameOf = (addr) => ACCOUNTS.find((a) => a.account.address.toLowerCase() === addr.toLowerCase())?.name ?? addr.slice(0, 8);

const HOOK_ABI = parseAbi([
  "function curator() view returns (address)",
  "function noticePeriod() view returns (uint64)",
  "function executionWindow() view returns (uint64)",
  "function tickLower() view returns (int24)",
  "function tickUpper() view returns (int24)",
  "function pending() view returns (int24 tickLower, int24 tickUpper, uint64 executableAt, uint64 expiresAt, uint160 minSqrtPriceX96, uint160 maxSqrtPriceX96)",
  "function totalShares() view returns (uint256)",
  "function sharesOf(address) view returns (uint256)",
  "function getPositionLiquidity() view returns (uint128)",
  "function getLiquidityForAmounts(uint256 amount0, uint256 amount1) view returns (uint128)",
  "function deposit(uint128 liquidity, uint256 amount0Max, uint256 amount1Max, uint256 deadline) payable returns (uint256 shares)",
  "function withdraw(uint256 shares, uint256 amount0Min, uint256 amount1Min, uint256 deadline) returns (uint256 amount0, uint256 amount1)",
  "function collect() returns (uint256 amount0, uint256 amount1)",
  "function announceRangeChange(int24 newTickLower, int24 newTickUpper, uint160 minSqrtPriceX96, uint160 maxSqrtPriceX96)",
  "function cancelRangeChange()",
  "function executeRangeChange()",
  "event Deposit(address indexed lp, uint256 shares, uint128 liquidity, uint256 amount0, uint256 amount1)",
  "event Withdraw(address indexed lp, uint256 shares, uint128 liquidity, uint256 amount0, uint256 amount1)",
  "event Collect(address indexed lp, uint256 amount0, uint256 amount1)",
  "event RangeChangeAnnounced(int24 tickLower, int24 tickUpper, uint160 minSqrtPriceX96, uint160 maxSqrtPriceX96, uint64 executableAt, uint64 expiresAt)",
  "event RangeChangeCancelled(int24 tickLower, int24 tickUpper)",
  "event RangeChangeExecuted(int24 oldTickLower, int24 oldTickUpper, int24 newTickLower, int24 newTickUpper, uint128 newLiquidity)",
  "error NotCurator()", "error InvalidRange()", "error InvalidConfig()", "error PoolAlreadyInitialized()",
  "error InvalidNativeValue()", "error OnlyPoolManagerCanSendEth()", "error LiquidityOnlyViaHook()",
  "error DeadlinePassed()", "error ZeroAmount()", "error InsufficientShares()", "error NoActiveLiquidity()",
  "error SlippageExceeded()", "error NoPendingChange()", "error NoticePeriodActive(uint256 executableAt)",
  "error ChangeExpired(uint256 expiredAt)", "error PriceOutOfBounds(uint160 sqrtPriceX96)",
  "error InvalidPriceBounds()", "error EmptyRange()", "error RebalanceShortfall()",
]);
const ERC20_ABI = parseAbi(["function balanceOf(address) view returns (uint256)"]);
const ROUTER_ABI = parseAbi([
  "function swapExactTokensForTokens(uint256 amountIn, uint256 amountOutMin, bool zeroForOne, (address currency0, address currency1, uint24 fee, int24 tickSpacing, address hooks) poolKey, bytes hookData, address receiver, uint256 deadline) payable returns (int256)",
]);
const PM_ABI = parseAbi(["function extsload(bytes32 slot) view returns (bytes32)"]);

// Plain-language explanations for the hook's errors.
const ERROR_TEXT = {
  NoticePeriodActive: "The notice period isn't over yet. The curator can't skip the wait.",
  ChangeExpired: "The proposal expired. The curator has to propose again.",
  PriceOutOfBounds: "The price has moved outside the limits the curator promised.",
  NotCurator: "Only the curator can do this.",
  NoPendingChange: "There's no proposal to act on.",
  InvalidRange: "That range isn't allowed (it may be the same as the current one).",
  InvalidPriceBounds: "Min price bound must be below max.",
  EmptyRange: "The pot's money can't be used in that range at today's price. Propose a different one.",
  InsufficientShares: "You don't own that much of the pot.",
  ZeroAmount: "Amount is too small.",
  SlippageExceeded: "Price moved too much for the limits.",
  NoActiveLiquidity: "The position has no active liquidity.",
};

const Q96 = 2 ** 96;
const MIN_SQRT = 4295128739n;
const MAX_SQRT = 1461446703485210103287273052203988822378723970342n;
const tickToPrice = (t) => Math.pow(1.0001, t);
const sqrtAtTick = (t) => {
  const v = BigInt(Math.floor(Math.sqrt(Math.pow(1.0001, t)) * Q96));
  return v < MIN_SQRT ? MIN_SQRT : v > MAX_SQRT ? MAX_SQRT - 1n : v;
};
const sqrtToTick = (s) => Math.log((Number(s) / Q96) ** 2) / Math.log(1.0001);

let D; // deployment
let POOL_KEY;
let POOL_SLOT;
let current = ACCOUNTS[1]; // start as Alice
let busy = false;
let S = null; // latest state
let chainAnchor = { ts: 0, wall: 0 };
const blockTimes = new Map();

// ---------------------------------------------------------------------------
// Formatting
// ---------------------------------------------------------------------------

const fmt = (v, d = 4) => Number(formatUnits(v, 18)).toLocaleString(undefined, { minimumFractionDigits: d, maximumFractionDigits: d });
const fmtPrice = (p) => p.toLocaleString(undefined, { maximumFractionDigits: 4, minimumFractionDigits: 4 });
const chainNow = () => chainAnchor.ts + Math.floor((Date.now() - chainAnchor.wall) / 1000);
function fmtDuration(sec) {
  sec = Math.max(0, Math.floor(sec));
  const d = Math.floor(sec / 86400), h = Math.floor((sec % 86400) / 3600), m = Math.floor((sec % 3600) / 60), s = sec % 60;
  return d > 0 ? `${d}d ${String(h).padStart(2, "0")}h ${String(m).padStart(2, "0")}m` : `${String(h).padStart(2, "0")}:${String(m).padStart(2, "0")}:${String(s).padStart(2, "0")}`;
}
const fmtDate = (ts) => new Date(ts * 1000).toLocaleString(undefined, { month: "short", day: "numeric", hour: "2-digit", minute: "2-digit" });
const esc = (s) => String(s).replace(/[&<>"]/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;" }[c]));

// ---------------------------------------------------------------------------
// Reading state
// ---------------------------------------------------------------------------

const hookRead = (functionName, args = []) => pub.readContract({ address: D.hook, abi: HOOK_ABI, functionName, args });

async function readSlot0() {
  const word = BigInt(await pub.readContract({ address: D.poolManager, abi: PM_ABI, functionName: "extsload", args: [POOL_SLOT] }));
  const sqrtPriceX96 = word & ((1n << 160n) - 1n);
  let tick = Number((word >> 160n) & 0xffffffn);
  if (tick >= 0x800000) tick -= 0x1000000;
  return { sqrtPriceX96, tick };
}

async function claimable(addr) {
  // Simulating collect() returns the exact amounts, including fees not yet pulled from the pool.
  try {
    const { result } = await pub.simulateContract({ address: D.hook, abi: HOOK_ABI, functionName: "collect", account: addr });
    return result;
  } catch { return [0n, 0n]; }
}

async function load() {
  const block = await pub.getBlock();
  chainAnchor = { ts: Number(block.timestamp), wall: Date.now() };
  const [tickLower, tickUpper, pending, totalShares, liquidity, slot0] = await Promise.all([
    hookRead("tickLower"), hookRead("tickUpper"), hookRead("pending"), hookRead("totalShares"),
    hookRead("getPositionLiquidity"), readSlot0(),
  ]);
  const lps = await Promise.all(LPS.map(async (a) => ({
    ...a,
    shares: await hookRead("sharesOf", [a.account.address]),
    owed: await claimable(a.account.address),
  })));
  const balances = await Promise.all(ACCOUNTS.map(async (a) => ({
    id: a.id,
    t0: await pub.readContract({ address: D.token0, abi: ERC20_ABI, functionName: "balanceOf", args: [a.account.address] }),
    t1: await pub.readContract({ address: D.token1, abi: ERC20_ABI, functionName: "balanceOf", args: [a.account.address] }),
  })));
  const logs = await pub.getContractEvents({ address: D.hook, abi: HOOK_ABI, fromBlock: 0n });
  for (const l of logs) {
    if (!blockTimes.has(l.blockNumber)) blockTimes.set(l.blockNumber, Number((await pub.getBlock({ blockNumber: l.blockNumber })).timestamp));
  }
  S = {
    tickLower: Number(tickLower), tickUpper: Number(tickUpper),
    pending: {
      tickLower: Number(pending[0]), tickUpper: Number(pending[1]),
      executableAt: Number(pending[2]), expiresAt: Number(pending[3]),
      minSqrt: pending[4], maxSqrt: pending[5],
    },
    totalShares, liquidity, slot0, lps, balances, logs,
  };
  render();
}


// ---------------------------------------------------------------------------
// Helpers for plain-language display
// ---------------------------------------------------------------------------

const DEPOSIT_AMOUNT = "250";
const SHIFT = 600; // how far "move up/down" shifts the range, in ticks (~6% in price)
const BOUND = 120; // execution only allowed within ±120 ticks (~1.2%) of the price at proposal time

// Only touch the DOM when something changed, so a once-a-second refresh never eats a click.
function setHTML(id, html) {
  const el = document.getElementById(id);
  if (el.dataset.html !== html) { el.innerHTML = html; el.dataset.html = html; }
}
const fmtCoarse = (sec) => {
  const mins = Math.ceil(Math.max(0, sec) / 60);
  const d = Math.floor(mins / 1440), h = Math.floor((mins % 1440) / 60), m = mins % 60;
  return d > 0 ? `${d}d ${h}h ${m}m` : `${h}h ${m}m`;
};

// "6 hours" / "2 days", read from the contract so the text always matches the deployment.
function noticeLen() {
  const s = Number(D.noticePeriod);
  return s % 86400 === 0 ? `${s / 86400} day${s === 86400 ? "" : "s"}` : s % 3600 === 0 ? `${s / 3600} hour${s === 3600 ? "" : "s"}` : `${Math.round(s / 60)} minutes`;
}
const noticeAdj = () => noticeLen().replace(/ (\w+?)s?$/, "-$1"); // "6 hours" -> "6-hour"

const p2 = (t) => tickToPrice(t).toFixed(2);
const rangeText = (lo, hi) => `${p2(lo)} – ${p2(hi)}`;
const lp = (id) => S.lps.find((l) => l.id === id);
const pct = (shares) => (S.totalShares > 0n ? Number((shares * 10000n) / S.totalShares) / 100 : 0);
const hasLog = (name, pred = () => true) => S.logs.some((l) => l.eventName === name && pred(l.args));
const depositedBy = (id) => hasLog("Deposit", (a) => a.lp.toLowerCase() === lp(id).account.address.toLowerCase());

function phase() {
  const p = S.pending;
  if (!p.executableAt) return "none";
  const now = chainNow();
  if (now < p.executableAt) return "notice";
  if (now <= p.expiresAt) return "executable";
  return "expired";
}

// ---------------------------------------------------------------------------
// Rendering
// ---------------------------------------------------------------------------

function nextStep() {
  const ph = phase();
  const owedAny = S.lps.some((l) => l.owed[0] + l.owed[1] > 0n);
  if (!depositedBy("alice")) return "Click <b>Alice</b>, then <b>Deposit</b>. She puts money into the shared pot.";
  if (!depositedBy("bob")) return "Click <b>Bob</b>, then <b>Deposit</b>. Now two people share the pot.";
  if (!hasLog("RangeChangeAnnounced") && !owedAny) return "Click <b>Trader</b>, then <b>Make trades</b>. Every trade pays a small fee to Alice and Bob.";
  if (ph === "none" && !hasLog("RangeChangeExecuted")) return `Click <b>Curator</b>, then <b>Propose moving the range up</b>. That starts a ${noticeAdj()} notice period.`;
  if (ph === "notice") {
    if (lp("bob").shares > 0n) return "The countdown is running. Try <b>Curator → Execute</b> (it gets blocked). Then <b>Bob → Withdraw everything</b>: Bob disagrees and leaves.";
    return `Bob left with his money. Now press <b>+${noticeLen()}</b> at the bottom of the page to end the notice period.`;
  }
  if (ph === "executable") return "The wait is over. Click <b>Curator</b>, then <b>Execute the move</b>.";
  if (ph === "expired") return "The proposal expired without being executed. The curator has to propose again.";
  if (lp("alice").owed.some((x) => x > 0n)) return "Done. Click <b>Alice</b>, then <b>Collect</b>. The money that didn't fit the new range goes back to her.";
  return "That's the whole story. To start over: Ctrl+C in the terminal, then run <code>./frontend/run.sh</code> again.";
}

function renderNext() {
  setHTML("next", `<b class="label">What to do next →</b><span>${nextStep()}</span>`);
}

function renderAccounts() {
  setHTML("accounts", ACCOUNTS.map((a) => `
    <button class="account ${a.id === current.id ? "active" : ""}" data-acc="${a.id}">
      <span class="who">${a.name}</span><span class="role">${a.role}</span>
    </button>`).join(""));
}

function renderStatus() {
  const ph = phase();
  const p = S.pending;
  const now = chainNow();
  document.getElementById("statusCard").className = `card status ${ph}`;
  const title = document.getElementById("statusTitle");
  const text = document.getElementById("statusText");
  const cd = document.getElementById("countdown");
  const lo = p2(sqrtToTick(p.minSqrt)), hi = p2(sqrtToTick(p.maxSqrt));

  if (ph === "none" || ph === "expired") {
    title.textContent = S.totalShares === 0n ? "The pot is empty" : `The money sits in the price range ${rangeText(S.tickLower, S.tickUpper)}`;
    text.textContent = ph === "expired"
      ? "The curator's last proposal expired without being executed, so nothing changed."
      : `Nothing is planned. To move the money, the curator must propose a move and then wait ${noticeLen()}.`;
    cd.innerHTML = "";
  } else if (ph === "notice") {
    title.textContent = `The curator wants to move the money: ${rangeText(S.tickLower, S.tickUpper)} → ${rangeText(p.tickLower, p.tickUpper)}`;
    text.textContent = "Nothing can happen until the countdown ends. Anyone who disagrees can take their money out now.";
    cd.innerHTML = `<small>Can be executed in</small>${fmtDuration(p.executableAt - now)}`;
  } else {
    title.textContent = `The wait is over: the curator may now move the money to ${rangeText(p.tickLower, p.tickUpper)}`;
    text.textContent = `Only while the price stays between ${lo} and ${hi}, a limit set when the move was proposed.`;
    cd.innerHTML = `<small>Proposal expires in</small>${fmtDuration(p.expiresAt - now)}`;
  }
  renderChart(ph === "notice" || ph === "executable");
}

function renderChart(showProposal) {
  const p = S.pending;
  const tick = S.slot0.tick;
  const pts = [S.tickLower, S.tickUpper, tick];
  if (showProposal) pts.push(p.tickLower, p.tickUpper);
  const span = Math.max(...pts) - Math.min(...pts);
  const lo = Math.min(...pts) - Math.max(250, span * 0.12), hi = Math.max(...pts) + Math.max(250, span * 0.12);
  const W = 1000, x = (t) => ((t - lo) / (hi - lo)) * W;
  const bar = (a, b, y, cls, label, color) =>
    `<rect x="${x(a)}" y="${y}" width="${x(b) - x(a)}" height="38" rx="8" class="${cls}"/>
     <text x="${x(a) + 12}" y="${y + 24}" fill="${color}" class="lbl">${label}</text>`;
  setHTML("rangeViz", `
    <svg viewBox="0 -18 ${W} 150" preserveAspectRatio="none">
      <style>
        .cur{fill:rgba(95,208,197,.2);stroke:#5fd0c5;stroke-width:1.5}
        .prop{fill:rgba(242,179,91,.14);stroke:#f2b35b;stroke-width:1.5;stroke-dasharray:6 4}
        .lbl{font:600 14px "Space Grotesk"}
      </style>
      ${bar(S.tickLower, S.tickUpper, 14, "cur", `now: ${rangeText(S.tickLower, S.tickUpper)}`, "#5fd0c5")}
      ${showProposal ? bar(p.tickLower, p.tickUpper, 66, "prop", `proposed: ${rangeText(p.tickLower, p.tickUpper)}`, "#f2b35b") : ""}
      <line x1="${x(tick)}" x2="${x(tick)}" y1="0" y2="120" stroke="#e7eef5" stroke-width="2"/>
      <text x="${x(tick)}" y="-4" text-anchor="middle" fill="#e7eef5" font-size="14" font-family="JetBrains Mono">price ${p2(tick)}</text>
    </svg>
    <div class="legend">
      <span><i style="background:rgba(95,208,197,.55)"></i>Where the money is now (it only earns fees while the price is inside)</span>
      ${showProposal ? `<span><i style="background:rgba(242,179,91,.55)"></i>Where the curator wants to move it</span>` : ""}
      <span><i style="background:#e7eef5"></i>Today's price (TKB per TKA)</span>
    </div>`);
}

function renderActions() {
  const ph = phase();
  let html;
  const dis = busy ? "disabled" : "";

  if (current.id === "alice" || current.id === "bob") {
    const me = lp(current.id);
    const warn = ph === "notice" && me.shares > 0n
      ? `<div class="warnbox">The curator wants to move your money to <b>${rangeText(S.pending.tickLower, S.pending.tickUpper)}</b> in ${fmtCoarse(S.pending.executableAt - chainNow())}. Don't agree? Withdraw before then. You keep everything you're owed.</div>`
      : "";
    html = `
      <h3>You are ${current.name}</h3>
      <div class="kv"><span class="k">Your share of the pot</span><span class="v">${me.shares > 0n ? pct(me.shares).toFixed(1) + "%" : "nothing yet"}</span></div>
      <div class="kv"><span class="k">Ready to collect</span><span class="v">${fmt(me.owed[0], 2)} TKA · ${fmt(me.owed[1], 2)} TKB</span></div>
      ${warn}
      <div class="stack">
        <button data-act="deposit" ${dis}>Deposit ${DEPOSIT_AMOUNT} TKA + ${DEPOSIT_AMOUNT} TKB</button>
        <div class="explain">Put money into the shared pot.</div>
        <button class="warn" data-act="withdrawAll" ${busy || me.shares === 0n ? "disabled" : ""}>Withdraw everything</button>
        <div class="explain">Take all your money out, plus fees. Always allowed, even while a move is pending.</div>
        <button class="ghost" data-act="collect" ${busy || me.owed[0] + me.owed[1] === 0n ? "disabled" : ""}>Collect</button>
        <div class="explain">Claim your fees (and leftovers from a move) without leaving the pot.</div>
      </div>`;
  } else if (current.id === "curator") {
    const pendingNow = ph === "notice" || ph === "executable";
    const up = [S.tickLower + SHIFT, S.tickUpper + SHIFT], down = [S.tickLower - SHIFT, S.tickUpper - SHIFT];
    html = `
      <h3>You are the Curator</h3>
      <div class="kv"><span class="k">Money sits in</span><span class="v">${rangeText(S.tickLower, S.tickUpper)}</span></div>
      <div class="kv"><span class="k">Your proposal</span><span class="v">${pendingNow ? rangeText(S.pending.tickLower, S.pending.tickUpper) : "none"}</span></div>
      <div class="stack">
        ${pendingNow ? `
          <button data-act="execute" ${dis}>Execute the move${ph === "notice" ? ` (allowed in ${fmtCoarse(S.pending.executableAt - chainNow())})` : ""}</button>
          <div class="explain">${ph === "notice" ? "Try it: the contract blocks it until the notice period is over." : "Moves everyone who stayed into the new range."}</div>
          <button class="danger" data-act="cancel" ${dis}>Cancel the proposal</button>
          <div class="explain">Changed your mind? Nothing moves.</div>` : `
          <button class="warn" data-act="propose" data-lo="${up[0]}" data-hi="${up[1]}" ${dis}>Propose moving the range up</button>
          <div class="explain">New range ${rangeText(...up)}. Starts a ${noticeAdj()} notice period.</div>
          <button class="ghost" data-act="propose" data-lo="${down[0]}" data-hi="${down[1]}" ${dis}>Propose moving the range down</button>
          <div class="explain">New range ${rangeText(...down)}. Starts a ${noticeAdj()} notice period.</div>`}
      </div>`;
  } else {
    html = `
      <h3>You are a Trader</h3>
      <p class="muted" style="margin-top:0">Traders swap tokens through this pool. Each trade pays a 0.30% fee, and that fee goes to Alice and Bob.</p>
      <div class="stack">
        <button data-act="trade" ${dis}>Make trades</button>
        <div class="explain">6 trades of 25 tokens, back and forth. The price ends up about where it started.</div>
      </div>`;
  }
  setHTML("actionCard", html);
}

function renderOwners() {
  setHTML("owners", S.lps.map((l) => {
    const left = l.shares === 0n && depositedBy(l.id);
    const share = pct(l.shares);
    return `<div class="owner ${l.shares === 0n ? "gone" : ""}">
      <div class="top"><b>${l.name}</b><span>${l.shares > 0n ? share.toFixed(1) + "%" : left ? "left the pot" : "not in yet"}</span></div>
      <div class="bar"><div style="width:${share}%"></div></div>
    </div>`;
  }).join(""));
}

function renderActivity() {
  const items = [...S.logs].reverse().slice(0, 7).map((l) => {
    const a = l.args;
    switch (l.eventName) {
      case "Deposit": return `${nameOf(a.lp)} put in ${fmt(a.amount0, 0)} TKA + ${fmt(a.amount1, 0)} TKB`;
      case "Withdraw": return `${nameOf(a.lp)} took their money out (${fmt(a.amount0, 1)} TKA + ${fmt(a.amount1, 1)} TKB)`;
      case "Collect": return `${nameOf(a.lp)} received ${fmt(a.amount0, 2)} TKA + ${fmt(a.amount1, 2)} TKB in fees/leftovers`;
      case "RangeChangeAnnounced": return `Curator proposed moving to ${rangeText(Number(a.tickLower), Number(a.tickUpper))}`;
      case "RangeChangeCancelled": return "Curator cancelled the proposal";
      case "RangeChangeExecuted": return `The money moved to ${rangeText(Number(a.newTickLower), Number(a.newTickUpper))}`;
      default: return l.eventName;
    }
  });
  setHTML("activity", items.length
    ? items.map((t) => `<li>${esc(t)}</li>`).join("")
    : `<li class="empty">Nothing yet.</li>`);
}

function render() {
  if (!S) return;
  renderNext();
  renderStatus();
  renderAccounts();
  renderActions();
  renderOwners();
  renderActivity();
  document.getElementById("chainTime").textContent = fmtDate(chainNow());
}

// ---------------------------------------------------------------------------
// Transactions
// ---------------------------------------------------------------------------

function toast(html, kind = "ok") {
  const t = document.getElementById("toast");
  t.className = `toast show ${kind}`;
  t.innerHTML = html;
  clearTimeout(toast.timer);
  toast.timer = setTimeout(() => (t.className = "toast"), kind === "err" ? 7000 : 3500);
}

function explain(err) {
  if (err instanceof BaseError) {
    const rev = err.walk((e) => e instanceof ContractFunctionRevertedError);
    if (rev?.data?.errorName) {
      const name = rev.data.errorName;
      return `<b>Blocked by the contract (${name})</b><br>${ERROR_TEXT[name] ?? ""}`;
    }
    return `<b>Failed</b><br>${esc(err.shortMessage)}`;
  }
  return `<b>Not sent</b><br>${esc(err.message ?? err)}`;
}

async function send({ address = D.hook, abi = HOOK_ABI, functionName, args = [] }) {
  const wallet = createWalletClient({ chain: anvil, transport, account: current.account });
  const { request } = await pub.simulateContract({ address, abi, functionName, args, account: current.account });
  const hash = await wallet.writeContract(request);
  await pub.waitForTransactionReceipt({ hash });
}

const deadline = () => BigInt(chainNow() + 3600);

const ACTIONS = {
  async deposit() {
    const amt = parseUnits(DEPOSIT_AMOUNT, 18);
    const liq = await hookRead("getLiquidityForAmounts", [amt, amt]);
    if (liq === 0n) throw new Error("That amount can't be used in the current range at today's price.");
    const max = amt + amt / 1000n + 1n;
    await send({ functionName: "deposit", args: [liq, max, max, deadline()] });
    return `${current.name} put money into the pot.`;
  },
  async withdrawAll() {
    await send({ functionName: "withdraw", args: [lp(current.id).shares, 0n, 0n, deadline()] });
    return `${current.name} took everything out, including fees.`;
  },
  async collect() {
    await send({ functionName: "collect" });
    return `${current.name} collected what they were owed.`;
  },
  async propose(btn) {
    const lo = Number(btn.dataset.lo), hi = Number(btn.dataset.hi), t = S.slot0.tick;
    await send({ functionName: "announceRangeChange", args: [lo, hi, sqrtAtTick(t - BOUND), sqrtAtTick(t + BOUND)] });
    return `Move to ${rangeText(lo, hi)} proposed. Everyone has ${noticeLen()} to react.`;
  },
  async execute() {
    await send({ functionName: "executeRangeChange" });
    return "The money moved to the new range.";
  },
  async cancel() {
    await send({ functionName: "cancelRangeChange" });
    return "Proposal cancelled. Nothing moved.";
  },
  async trade() {
    const amt = parseUnits("25", 18);
    for (let i = 0; i < 6; i++) {
      await send({
        address: D.swapRouter, abi: ROUTER_ABI, functionName: "swapExactTokensForTokens",
        args: [amt, 0n, i % 2 === 0, POOL_KEY, "0x", current.account.address, deadline()],
      });
    }
    return "6 trades done. Alice and Bob earned fees.";
  },
};

document.addEventListener("click", async (e) => {
  const acc = e.target.closest("[data-acc]");
  if (acc) { current = ACCOUNTS.find((a) => a.id === acc.dataset.acc); render(); return; }
  const skip = e.target.closest("[data-skip]");
  if (skip) {
    const secs = skip.dataset.skip === "notice" ? Number(D.noticePeriod) : Number(skip.dataset.skip);
    await test.increaseTime({ seconds: secs });
    await test.mine({ blocks: 1 });
    await load();
    toast(`<b>Skipped ahead</b><br>Chain time is now ${fmtDate(chainNow())}.`);
    return;
  }
  const btn = e.target.closest("[data-act]");
  if (btn && !busy) {
    busy = true; render();
    try { toast(`<b>Done</b><br>${await ACTIONS[btn.dataset.act](btn)}`); }
    catch (err) { console.warn(err); toast(explain(err), "err"); }
    busy = false;
    await load();
  }
});

// ---------------------------------------------------------------------------
// Boot
// ---------------------------------------------------------------------------

async function boot() {
  try {
    D = await (await fetch("deployment.json", { cache: "no-store" })).json();
  } catch {
    document.getElementById("statusTitle").textContent = "No deployment found";
    document.getElementById("statusText").textContent = "Run ./frontend/run.sh from the repo root.";
    return;
  }
  [D.noticePeriod, D.executionWindow] = await Promise.all([hookRead("noticePeriod"), hookRead("executionWindow")]);
  POOL_KEY = { currency0: D.token0, currency1: D.token1, fee: D.fee, tickSpacing: D.tickSpacing, hooks: D.hook };
  const poolId = keccak256(encodeAbiParameters(
    [{ type: "address" }, { type: "address" }, { type: "uint24" }, { type: "int24" }, { type: "address" }],
    [D.token0, D.token1, D.fee, D.tickSpacing, D.hook],
  ));
  POOL_SLOT = keccak256(concat([poolId, pad(toHex(6), { size: 32 })]));
  document.getElementById("skipBtn").textContent = `+${noticeLen()}`;
  await load();
  setInterval(render, 1000);
  setInterval(() => { if (!busy) load().catch(() => {}); }, 6000);
}

boot().catch((err) => {
  console.error(err);
  document.getElementById("statusTitle").textContent = "Can't reach the local chain";
  document.getElementById("statusText").textContent = "Start it with ./frontend/run.sh, then reload.";
});
