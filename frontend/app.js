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
  { id: "curator", name: "Curator", role: "Manages the range", key: "0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80" },
  { id: "alice", name: "Alice", role: "Liquidity provider", key: "0x59c6995e998f97a5a0044966f0945389dc9e86dae88c7a8412f4603b6b78690d" },
  { id: "bob", name: "Bob", role: "Liquidity provider", key: "0x5de4111afa1a4b94908f83103eb1f1706367c2e68ca870fc3fb9a804cdab365a" },
  { id: "trader", name: "Trader", role: "Swaps, pays fees", key: "0x7c852118294e51e653712a81e05800f419141751be58f605c371e15141b007a6" },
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
  NoticePeriodActive: "The notice period is still running. LPs get the full window to decide.",
  ChangeExpired: "The execution window passed. The curator has to announce again.",
  PriceOutOfBounds: "The pool price is outside the bounds the curator committed to.",
  NotCurator: "Only the curator can do this.",
  NoPendingChange: "There's no announced change.",
  InvalidRange: "Ticks must be multiples of 60, lower < upper, and different from the current range.",
  InvalidPriceBounds: "Min price bound must be below max.",
  EmptyRange: "The position's tokens can't provide any liquidity in that range at the current price.",
  InsufficientShares: "You don't have that many shares.",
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
// Rendering
// ---------------------------------------------------------------------------

function phase() {
  const p = S.pending;
  if (!p.executableAt) return "none";
  const now = chainNow();
  if (now < p.executableAt) return "notice";
  if (now <= p.expiresAt) return "executable";
  return "expired";
}

function renderAccounts() {
  const nav = document.getElementById("accounts");
  nav.innerHTML = ACCOUNTS.map((a) => {
    const b = S?.balances.find((x) => x.id === a.id);
    return `<button class="account ${a.id === current.id ? "active" : ""}" data-acc="${a.id}">
      <span class="who">${a.name}</span><span class="role">${a.role}</span>
      ${b && a.id !== "curator" ? `<span class="bal">${fmt(b.t0, 1)} TKA · ${fmt(b.t1, 1)} TKB</span>` : `<span class="bal">${a.account.address.slice(0, 10)}…</span>`}
    </button>`;
  }).join("");
}

function renderStatus() {
  const ph = phase();
  const p = S.pending;
  const card = document.getElementById("statusCard");
  card.className = `card status ${ph}`;
  const title = document.getElementById("statusTitle");
  const text = document.getElementById("statusText");
  const cd = document.getElementById("countdown");
  const bar = document.getElementById("phaseBar");
  const now = chainNow();

  if (ph === "none") {
    title.textContent = `Active range [${S.tickLower}, ${S.tickUpper}] · no change announced`;
    text.textContent = "Any range change must be announced here first, with notice before it can take effect.";
    cd.innerHTML = "";
    bar.innerHTML = "";
  } else {
    const announcedAt = p.executableAt - Number(D.noticePeriod);
    const noticePct = Math.min(1, Math.max(0, (now - announcedAt) / Number(D.noticePeriod)));
    const execPct = Math.min(1, Math.max(0, (now - p.executableAt) / Number(D.executionWindow)));
    const cols = `grid-template-columns:${Number(D.noticePeriod)}fr ${Number(D.executionWindow)}fr`;
    bar.innerHTML = `
      <div class="phase-row phase-labels" style="${cols}"><span>Notice period · LPs can exit</span><span>Execution window</span></div>
      <div class="phase-row" style="${cols}">
        <div class="phase"><div class="fill" style="width:${noticePct * 100}%"></div></div>
        <div class="phase exec"><div class="fill" style="width:${execPct * 100}%"></div></div>
      </div>`;
    const lo = fmtPrice(tickToPrice(sqrtToTick(p.minSqrt))), hi = fmtPrice(tickToPrice(sqrtToTick(p.maxSqrt)));
    if (ph === "notice") {
      title.textContent = `Range change announced: [${S.tickLower}, ${S.tickUpper}] → [${p.tickLower}, ${p.tickUpper}]`;
      text.innerHTML = `Notice period. LPs who disagree can withdraw now. Can only execute while the price is between <b>${lo}</b> and <b>${hi}</b>.`;
      cd.innerHTML = `<small>Executable in</small>${fmtDuration(p.executableAt - now)}`;
    } else if (ph === "executable") {
      title.textContent = `Ready to execute: [${S.tickLower}, ${S.tickUpper}] → [${p.tickLower}, ${p.tickUpper}]`;
      text.innerHTML = `Notice period over. The curator can execute while the price is between <b>${lo}</b> and <b>${hi}</b>.`;
      cd.innerHTML = `<small>Window closes in</small>${fmtDuration(p.expiresAt - now)}`;
    } else {
      title.textContent = `Announced change to [${p.tickLower}, ${p.tickUpper}] expired`;
      text.textContent = "It wasn't executed in time and can no longer happen. The curator must announce again.";
      cd.innerHTML = "";
    }
  }

  renderRange();

  const price = tickToPrice(S.slot0.tick);
  document.getElementById("poolStats").innerHTML = [
    ["Price (TKB per TKA)", fmtPrice(price)],
    ["Current tick", S.slot0.tick],
    ["Total shares", fmt(S.totalShares, 2)],
    ["Position liquidity", fmt(S.liquidity, 2)],
  ].map(([k, v]) => `<div class="stat"><div class="k">${k}</div><div class="v">${v}</div></div>`).join("");
}

function renderRange() {
  const p = S.pending;
  const showPending = phase() === "notice" || phase() === "executable";
  const pts = [S.tickLower, S.tickUpper, S.slot0.tick];
  if (showPending) pts.push(p.tickLower, p.tickUpper, sqrtToTick(p.minSqrt), sqrtToTick(p.maxSqrt));
  let lo = Math.min(...pts), hi = Math.max(...pts);
  const pad = Math.max(300, (hi - lo) * 0.18);
  lo -= pad; hi += pad;
  const W = 1000;
  const x = (t) => ((t - lo) / (hi - lo)) * W;
  const band = (a, b, y, h, cls) => `<rect x="${x(a)}" y="${y}" width="${Math.max(2, x(b) - x(a))}" height="${h}" rx="6" class="${cls}"/>`;

  let ticksSvg = "";
  const step = Math.pow(10, Math.floor(Math.log10((hi - lo) / 4))) * (((hi - lo) / Math.pow(10, Math.floor(Math.log10((hi - lo) / 4)))) > 20 ? 5 : 2);
  for (let t = Math.ceil(lo / step) * step; t <= hi; t += step) {
    ticksSvg += `<line x1="${x(t)}" x2="${x(t)}" y1="122" y2="128" stroke="#3a4d62"/>
      <text x="${x(t)}" y="143" text-anchor="middle" fill="#8a9bad" font-size="12" font-family="JetBrains Mono">${fmtPrice(tickToPrice(t)).replace(/0+$/, "").replace(/\.$/, "")}</text>`;
  }

  const priceX = x(S.slot0.tick);
  document.getElementById("rangeViz").innerHTML = `
    <svg viewBox="0 -14 ${W} 164" preserveAspectRatio="none">
      <style>
        .cur{fill:rgba(95,208,197,.22);stroke:#5fd0c5;stroke-width:1.5}
        .pend{fill:rgba(242,179,91,.16);stroke:#f2b35b;stroke-width:1.5;stroke-dasharray:6 4}
        .bounds{fill:rgba(255,255,255,.05)}
        .lbl{font:600 12px "Space Grotesk";}
      </style>
      <line x1="0" x2="${W}" y1="122" y2="122" stroke="#243242"/>
      ${showPending ? band(sqrtToTick(p.minSqrt), sqrtToTick(p.maxSqrt), -6, 128, "bounds") : ""}
      ${band(S.tickLower, S.tickUpper, 22, 36, "cur")}
      <text x="${x(S.tickLower) + 8}" y="45" class="lbl" fill="#5fd0c5">current [${S.tickLower}, ${S.tickUpper}]</text>
      ${showPending ? band(p.tickLower, p.tickUpper, 68, 36, "pend") + `<text x="${x(p.tickLower) + 8}" y="91" class="lbl" fill="#f2b35b">announced [${p.tickLower}, ${p.tickUpper}]</text>` : ""}
      <line x1="${priceX}" x2="${priceX}" y1="0" y2="122" stroke="#e7eef5" stroke-width="2"/>
      <circle cx="${priceX}" cy="0" r="5" fill="#e7eef5"/>
      <text x="${priceX}" y="-4" dx="9" fill="#e7eef5" font-size="12" font-family="JetBrains Mono">price ${fmtPrice(tickToPrice(S.slot0.tick))}</text>
      ${ticksSvg}
    </svg>
    <div class="legend">
      <span><i style="background:rgba(95,208,197,.5)"></i>Current range</span>
      ${showPending ? `<span><i style="background:rgba(242,179,91,.5)"></i>Announced range</span><span><i style="background:rgba(255,255,255,.15)"></i>Allowed execution price</span>` : ""}
      <span><i style="background:#e7eef5"></i>Pool price</span>
    </div>`;
}

function renderLPs() {
  document.getElementById("lpRows").innerHTML = S.lps.map((l) => {
    const pct = S.totalShares > 0n ? (Number((l.shares * 10000n) / S.totalShares) / 100).toFixed(2) + "%" : "–";
    return `<tr class="${l.shares === 0n ? "gone" : ""}"><td>${l.name}</td><td>${fmt(l.shares, 2)}</td><td>${l.shares === 0n ? "–" : pct}</td><td>${fmt(l.owed[0])}</td><td>${fmt(l.owed[1])}</td></tr>`;
  }).join("");
}

function renderActivity() {
  const items = [...S.logs].reverse().map((l) => {
    const t = blockTimes.get(l.blockNumber);
    const a = l.args;
    let tag = "", cls = "", body = "";
    switch (l.eventName) {
      case "Deposit": tag = "Deposit"; body = `${nameOf(a.lp)} deposited ${fmt(a.amount0, 2)} TKA + ${fmt(a.amount1, 2)} TKB`; break;
      case "Withdraw": tag = "Withdraw"; cls = "withdraw"; body = `${nameOf(a.lp)} withdrew ${fmt(a.amount0, 2)} TKA + ${fmt(a.amount1, 2)} TKB`; break;
      case "Collect": tag = "Collect"; body = `${nameOf(a.lp)} received ${fmt(a.amount0)} TKA + ${fmt(a.amount1)} TKB (fees & leftovers)`; break;
      case "RangeChangeAnnounced": tag = "Announced"; cls = "announce"; body = `Curator announced range [${a.tickLower}, ${a.tickUpper}], executable ${fmtDate(Number(a.executableAt))}`; break;
      case "RangeChangeCancelled": tag = "Cancelled"; cls = "cancel"; body = `Curator cancelled the change to [${a.tickLower}, ${a.tickUpper}]`; break;
      case "RangeChangeExecuted": tag = "Executed"; cls = "execute"; body = `Range moved [${a.oldTickLower}, ${a.oldTickUpper}] → [${a.newTickLower}, ${a.newTickUpper}]`; break;
    }
    return `<li><time>${t ? fmtDate(t) : ""}</time><div><span class="tag ${cls}">${tag}</span> · ${esc(body)}</div></li>`;
  });
  document.getElementById("activity").innerHTML = items.length ? items.join("") : `<li class="empty">Nothing yet. Make a deposit as Alice or Bob.</li>`;
}

// The action card depends on who you're acting as. Inputs keep their values across refreshes.
let renderedFor = null;
function renderActions() {
  const el = document.getElementById("actionCard");
  if (renderedFor !== current.id) {
    renderedFor = current.id;
    if (current.id === "alice" || current.id === "bob") el.innerHTML = lpTemplate();
    else if (current.id === "curator") el.innerHTML = curatorTemplate();
    else el.innerHTML = traderTemplate();
  }
  if (current.id === "alice" || current.id === "bob") {
    const me = S.lps.find((l) => l.id === current.id);
    document.getElementById("myShares").textContent = fmt(me.shares, 2);
    document.getElementById("myPct").textContent = S.totalShares > 0n ? (Number((me.shares * 10000n) / S.totalShares) / 100).toFixed(2) + "%" : "–";
    document.getElementById("myOwed").textContent = `${fmt(me.owed[0])} TKA · ${fmt(me.owed[1])} TKB`;
    const ph = phase();
    const warn = document.getElementById("lpWarn");
    if (ph === "notice" && me.shares > 0n) {
      warn.style.display = "block";
      warn.innerHTML = `The curator wants to move your liquidity to <b>[${S.pending.tickLower}, ${S.pending.tickUpper}]</b> in ${fmtDuration(S.pending.executableAt - chainNow())}. Don't agree? Withdraw before then; you keep your full share and fees.`;
    } else warn.style.display = "none";
    for (const b of el.querySelectorAll("[data-needs-shares]")) b.disabled = me.shares === 0n;
  }
  if (current.id === "curator") {
    const ph = phase();
    const ex = document.getElementById("btnExecute");
    ex.textContent = ph === "notice" ? `Execute (in ${fmtDuration(S.pending.executableAt - chainNow())})` : "Execute range change";
    ex.classList.toggle("warn", ph !== "executable");
    ex.disabled = ph === "none" || ph === "expired";
    document.getElementById("btnCancel").disabled = ph === "none";
    document.getElementById("curNow").textContent = `Current range [${S.tickLower}, ${S.tickUpper}] · price tick ${S.slot0.tick}`;
    updateAnnounceHints();
  }
}

const lpTemplate = () => `
  <div class="eyebrow">Acting as ${current.name} · liquidity provider</div>
  <div class="mypos">
    <div class="stat"><div class="k">Your shares</div><div class="v" id="myShares">–</div></div>
    <div class="stat"><div class="k">Your share of the pool</div><div class="v" id="myPct">–</div></div>
  </div>
  <div class="stat"><div class="k">Claimable now (fees + rebalance leftovers)</div><div class="v" id="myOwed">–</div></div>
  <div id="lpWarn" class="stat" style="display:none;margin-top:10px;border:1px solid rgba(242,179,91,.5);font-size:14px;line-height:1.45"></div>
  <div class="divider"></div>
  <h3>Deposit</h3>
  <label for="depAmt">Up to this much of each token</label>
  <input id="depAmt" value="250" inputmode="decimal" />
  <div class="row"><button data-act="deposit">Deposit</button></div>
  <div class="divider"></div>
  <h3>Exit or claim</h3>
  <p class="muted small" style="margin:0">Withdrawals are never blocked, including while a change is pending.</p>
  <div class="row">
    <button class="ghost" data-act="withdraw50" data-needs-shares>Withdraw 50%</button>
    <button class="warn" data-act="withdrawAll" data-needs-shares>Withdraw everything</button>
    <button class="ghost" data-act="collect" data-needs-shares>Collect fees</button>
  </div>`;

const curatorTemplate = () => `
  <div class="eyebrow">Acting as Curator</div>
  <p class="muted small" id="curNow" style="margin-top:0"></p>
  <h3>Announce a range change</h3>
  <div class="grid2">
    <div><label for="newLower">New lower tick</label><input id="newLower" value="0" /><div class="hint" id="hLower"></div></div>
    <div><label for="newUpper">New upper tick</label><input id="newUpper" value="1200" /><div class="hint" id="hUpper"></div></div>
  </div>
  <div class="presets">
    <button class="ghost" data-preset="up">Shift up</button>
    <button class="ghost" data-preset="down">Shift down</button>
    <button class="ghost" data-preset="wide">Widen ×2</button>
    <button class="ghost" data-preset="narrow">Narrow ½</button>
  </div>
  <label>Execution only allowed while the price tick is within ± this many ticks of today's</label>
  <input id="boundTicks" value="120" />
  <div class="hint" id="hBounds"></div>
  <div class="row">
    <button class="warn" data-act="announce">Announce (starts ${Number(D.noticePeriod) / 86400}-day notice)</button>
  </div>
  <div class="divider"></div>
  <h3>Pending change</h3>
  <div class="row" style="margin-top:0">
    <button id="btnExecute" data-act="execute">Execute range change</button>
    <button id="btnCancel" class="danger" data-act="cancel">Cancel</button>
  </div>`;

const traderTemplate = () => `
  <div class="eyebrow">Acting as Trader</div>
  <h3>Swap through the pool</h3>
  <p class="muted small" style="margin-top:0">Every swap pays the 0.30% fee to Headwind's LPs, and moves the price.</p>
  <label for="swapAmt">Amount in</label>
  <input id="swapAmt" value="25" inputmode="decimal" />
  <div class="row">
    <button data-act="sellA">Sell TKA → TKB</button>
    <button data-act="sellB">Sell TKB → TKA</button>
    <button class="ghost" data-act="churn">Round trip ×3 (fees, price ~unchanged)</button>
  </div>`;

function updateAnnounceHints() {
  const lo = Number(document.getElementById("newLower")?.value), hi = Number(document.getElementById("newUpper")?.value);
  const b = Number(document.getElementById("boundTicks")?.value);
  if (!Number.isFinite(lo)) return;
  document.getElementById("hLower").textContent = `price ${fmtPrice(tickToPrice(lo))}`;
  document.getElementById("hUpper").textContent = `price ${fmtPrice(tickToPrice(hi))}`;
  const t = S.slot0.tick;
  document.getElementById("hBounds").textContent = `price ${fmtPrice(tickToPrice(t - b))} – ${fmtPrice(tickToPrice(t + b))}`;
}

function render() {
  renderAccounts();
  renderStatus();
  renderActions();
  renderLPs();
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
      let extra = "";
      if (name === "NoticePeriodActive") extra = ` Executable ${fmtDate(Number(rev.data.args[0]))}.`;
      return `<b>Reverted: ${name}</b><br>${ERROR_TEXT[name] ?? ""}${extra}`;
    }
    return `<b>Failed</b><br>${esc(err.shortMessage)}`;
  }
  return `<b>Failed</b><br>${esc(err.message ?? err)}`;
}

async function send({ address = D.hook, abi = HOOK_ABI, functionName, args = [] }, successMsg) {
  const wallet = createWalletClient({ chain: anvil, transport, account: current.account });
  const { request } = await pub.simulateContract({ address, abi, functionName, args, account: current.account });
  const hash = await wallet.writeContract(request);
  await pub.waitForTransactionReceipt({ hash });
  if (successMsg) toast(`<b>Done</b><br>${successMsg}`);
}

const deadline = () => BigInt(chainNow() + 3600);
const val = (id) => document.getElementById(id).value.trim();

const ACTIONS = {
  async deposit() {
    const amt = parseUnits(val("depAmt") || "0", 18);
    const liq = await hookRead("getLiquidityForAmounts", [amt, amt]);
    if (liq === 0n) throw new Error("That amount can't add any liquidity at the current price and range.");
    const max = amt + amt / 1000n + 1n;
    await send({ functionName: "deposit", args: [liq, max, max, deadline()] }, `${current.name} deposited into the curated position.`);
  },
  async withdraw50() {
    const me = S.lps.find((l) => l.id === current.id);
    await send({ functionName: "withdraw", args: [me.shares / 2n, 0n, 0n, deadline()] }, `${current.name} withdrew half, plus fees owed.`);
  },
  async withdrawAll() {
    const me = S.lps.find((l) => l.id === current.id);
    await send({ functionName: "withdraw", args: [me.shares, 0n, 0n, deadline()] }, `${current.name} exited with their full share and fees.`);
  },
  async collect() { await send({ functionName: "collect" }, `${current.name} collected fees.`); },
  async announce() {
    const lo = Number(val("newLower")), hi = Number(val("newUpper")), b = Number(val("boundTicks"));
    const t = S.slot0.tick;
    await send({ functionName: "announceRangeChange", args: [lo, hi, sqrtAtTick(t - b), sqrtAtTick(t + b)] },
      `Range change to [${lo}, ${hi}] announced. LPs have ${Number(D.noticePeriod) / 86400} days to react.`);
  },
  async execute() { await send({ functionName: "executeRangeChange" }, "Liquidity moved to the announced range."); },
  async cancel() { await send({ functionName: "cancelRangeChange" }, "Announcement cancelled."); },
  async sellA() { await swap(true); },
  async sellB() { await swap(false); },
  async churn() {
    for (let i = 0; i < 3; i++) { await swap(true, true); await swap(false, true); }
    toast("<b>Done</b><br>6 swaps paid fees to the LPs.");
  },
};

async function swap(zeroForOne, quiet = false) {
  const amt = parseUnits(val("swapAmt") || "0", 18);
  await send({
    address: D.swapRouter, abi: ROUTER_ABI, functionName: "swapExactTokensForTokens",
    args: [amt, 0n, zeroForOne, POOL_KEY, "0x", current.account.address, deadline()],
  }, quiet ? null : `Swapped ${val("swapAmt")} ${zeroForOne ? "TKA → TKB" : "TKB → TKA"}.`);
}

function applyPreset(kind) {
  const base = [S.tickLower, S.tickUpper];
  const w = base[1] - base[0], mid = (base[0] + base[1]) / 2;
  const snap = (t) => Math.round(t / 60) * 60;
  let r;
  if (kind === "up") r = [base[0] + 600, base[1] + 600];
  if (kind === "down") r = [base[0] - 600, base[1] - 600];
  if (kind === "wide") r = [snap(mid - w), snap(mid + w)];
  if (kind === "narrow") r = [snap(mid - w / 4), snap(mid + w / 4)];
  document.getElementById("newLower").value = r[0];
  document.getElementById("newUpper").value = r[1];
  updateAnnounceHints();
}

document.addEventListener("click", async (e) => {
  const acc = e.target.closest("[data-acc]");
  if (acc) { current = ACCOUNTS.find((a) => a.id === acc.dataset.acc); render(); return; }
  const preset = e.target.closest("[data-preset]");
  if (preset) { applyPreset(preset.dataset.preset); return; }
  const skip = e.target.closest("[data-skip]");
  if (skip) {
    await test.increaseTime({ seconds: Number(skip.dataset.skip) });
    await test.mine({ blocks: 1 });
    await load();
    toast(`<b>Time skipped</b><br>Chain clock is now ${fmtDate(chainNow())}.`);
    return;
  }
  const btn = e.target.closest("[data-act]");
  if (btn) {
    btn.classList.add("busy");
    try { await ACTIONS[btn.dataset.act](); } catch (err) { console.error(err); toast(explain(err), "err"); }
    btn.classList.remove("busy");
    await load();
  }
});
document.addEventListener("input", (e) => { if (["newLower", "newUpper", "boundTicks"].includes(e.target.id)) updateAnnounceHints(); });

// ---------------------------------------------------------------------------
// Boot
// ---------------------------------------------------------------------------

async function boot() {
  try {
    D = await (await fetch("deployment.json", { cache: "no-store" })).json();
  } catch {
    document.getElementById("statusTitle").textContent = "No deployment found";
    document.getElementById("statusText").textContent = "Run frontend/run.sh from the repo root.";
    return;
  }
  [D.noticePeriod, D.executionWindow] = await Promise.all([hookRead("noticePeriod"), hookRead("executionWindow")]);
  POOL_KEY = { currency0: D.token0, currency1: D.token1, fee: D.fee, tickSpacing: D.tickSpacing, hooks: D.hook };
  const poolId = keccak256(encodeAbiParameters(
    [{ type: "address" }, { type: "address" }, { type: "uint24" }, { type: "int24" }, { type: "address" }],
    [D.token0, D.token1, D.fee, D.tickSpacing, D.hook],
  ));
  POOL_SLOT = keccak256(concat([poolId, pad(toHex(6), { size: 32 })]));
  await load();
  setInterval(() => { if (S) { renderStatus(); renderActions(); document.getElementById("chainTime").textContent = fmtDate(chainNow()); } }, 1000);
  setInterval(() => load().catch(() => {}), 6000);
}

boot().catch((err) => {
  console.error(err);
  document.getElementById("statusTitle").textContent = "Can't reach the local chain";
  document.getElementById("statusText").textContent = "Start it with frontend/run.sh, then reload.";
});
