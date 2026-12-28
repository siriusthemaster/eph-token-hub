import {
  EPH,
  EPH_MAINNET,
  LOCK_TIERS,
  ROLES,
  TIER_NAMES,
  ZERO_REDUCTION_BADGE,
  advanceStatus,
  appendConfirmed,
  bondReason,
  claimReason,
  completeUnbondReason,
  formatAmount,
  formatEth,
  loadHistory,
  monthlySavings,
  networkReason,
  parseAmount,
  quotaFor,
  requestUnbondReason,
  stakeReason,
  statusText,
  unstakeReason,
  type ActionContext,
  type FlowStatus,
  type HistoryRow,
  type LockTier,
  type RoleId,
} from "./model";
import {
  deserializeSim,
  newSimState,
  serializeSim,
  simApprove,
  simBond,
  simBonded,
  simClaim,
  simCompleteUnbond,
  simEarned,
  simRequestUnbond,
  simRouteFees,
  simScore,
  simSlash,
  simStake,
  simStaked,
  simUnstake,
  type SimState,
} from "./sim";
import { bondsAbi, erc20Abi, injected, insuranceAbi, oracleAbi, read, routerAbi, send, stakingAbi } from "./chain";

type Mode = "simulation" | "wallet";

interface PositionView {
  id: number;
  amount: bigint;
  tier: LockTier;
  unlockTime: number;
  open: boolean;
}
interface BondView {
  active: bigint;
  unbonding: bigint;
  availableAt: number;
  minBond: bigint;
  isActive: boolean;
}
interface View {
  now: number;
  balance: bigint;
  staked: bigint;
  bonded: bigint;
  score: bigint;
  earnedEth: bigint;
  earnedEph: bigint;
  allowanceStaking: bigint;
  allowanceBonds: bigint;
  positions: PositionView[];
  bonds: BondView[];
  insuranceSlashed: bigint;
  insuranceFeeEph: bigint;
  insuranceEth: bigint;
  claimsPaid: bigint;
  totalLocked: bigint;
  split: [number, number, number];
}

interface Addresses {
  eph: string;
  staking: string;
  bonds: string;
  insurance: string;
  router: string;
  oracle: string;
}

const LS = {
  mode: "ephHub.mode",
  sim: "ephHub.sim",
  history: "ephHub.history",
  addresses: "ephHub.addresses",
};

const store = {
  get(k: string): string | null {
    try {
      return localStorage.getItem(k);
    } catch {
      return null;
    }
  },
  set(k: string, v: string) {
    try {
      localStorage.setItem(k, v);
    } catch {
      /* storage unavailable: state stays in memory */
    }
  },
};

let mode: Mode = store.get(LS.mode) === "wallet" ? "wallet" : "simulation";
let sim: SimState = deserializeSim(store.get(LS.sim)) ?? newSimState();
let history: HistoryRow[] = loadHistory(store.get(LS.history));
let addresses: Addresses = (() => {
  try {
    return { eph: EPH_MAINNET, staking: "", bonds: "", insurance: "", router: "", oracle: "", ...JSON.parse(store.get(LS.addresses) || "{}") };
  } catch {
    return { eph: EPH_MAINNET, staking: "", bonds: "", insurance: "", router: "", oracle: "" };
  }
})();
let account: string | null = null;
let chainId: number | null = null;
let tab = "overview";
let view: View | null = null;
let loadError = "";
const flows: Record<string, { status: FlowStatus; error?: string }> = {};
const inputs: Record<string, string> = { stakeAmount: "", stakeTier: "0", calcAmount: "10000", calcOps: "200", calcFee: "0.5" };
for (const r of ROLES) inputs["bond" + r.id] = "";

const app = document.getElementById("app")!;

function ctx(): ActionContext {
  return { connected: account !== null, chainId, simulation: mode === "simulation" };
}

function esc(s: string): string {
  return s.replace(/[&<>"']/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" })[c]!);
}

function flowHtml(key: string): string {
  const f = flows[key] ?? { status: "Ready" as FlowStatus };
  return '<div class="status ' + f.status + '" data-flow="' + key + '">Status: ' + esc(statusText(f.status, f.error)) + "</div>";
}

function setFlow(key: string, next: FlowStatus, error?: string) {
  const cur = flows[key]?.status ?? "Ready";
  const status = advanceStatus(cur, next);
  flows[key] = { status, error: status === "Failed" ? error ?? flows[key]?.error : undefined };
}

function button(id: string, label: string, reason: string | null, cls = ""): string {
  return (
    '<div class="field"><button id="' + id + '" class="' + cls + '"' + (reason ? " disabled" : "") + ">" + esc(label) +
    '</button><div class="reason">' + (reason ? esc(reason) : "") + "</div></div>"
  );
}

function fmtTime(ts: number): string {
  return new Date(ts * 1000).toLocaleString("en-GB", { timeZone: "Europe/Bratislava" }) + " CET";
}

function countdown(until: number, now: number): string {
  if (now >= until) return "Unlocked";
  const s = until - now;
  const d = Math.floor(s / 86400);
  const h = Math.floor((s % 86400) / 3600);
  const m = Math.floor((s % 3600) / 60);
  return d + "d " + h + "h " + m + "m left";
}

// ------------------------------------------------------------------ data

function simView(): View {
  const e = simEarned(sim);
  const staked = simStaked(sim);
  const bonded = simBonded(sim);
  return {
    now: Math.floor(Date.now() / 1000) > sim.now ? Math.floor(Date.now() / 1000) : sim.now,
    balance: sim.wallet,
    staked,
    bonded,
    score: simScore(sim),
    earnedEth: e.eth,
    earnedEph: e.eph,
    allowanceStaking: sim.allowanceStaking,
    allowanceBonds: sim.allowanceBonds,
    positions: sim.positions.map((p) => ({ id: p.id, amount: p.amount, tier: p.tier, unlockTime: p.unlockTime, open: p.open })),
    bonds: sim.bonds.map((b, i) => ({
      active: b.active,
      unbonding: b.unbonding,
      availableAt: b.availableAt,
      minBond: ROLES[i].minBond,
      isActive: b.active >= ROLES[i].minBond,
    })),
    insuranceSlashed: sim.insuranceSlashed,
    insuranceFeeEph: sim.insuranceFeeEph,
    claimsPaid: sim.claimsPaid,
    insuranceEth: sim.insuranceEth,
    totalLocked: staked + bonded + sim.insuranceSlashed + sim.insuranceFeeEph,
    split: [40, 50, 10],
  };
}

function configured(): boolean {
  return [addresses.eph, addresses.staking, addresses.bonds, addresses.insurance, addresses.router, addresses.oracle].every((a) =>
    /^0x[0-9a-fA-F]{40}$/.test(a),
  );
}

async function walletView(): Promise<View | null> {
  const p = injected();
  if (!p || !account || !configured()) return null;
  const a = account;
  const [balance, allowS, allowB, staked, bonded, earned, count, block] = await Promise.all([
    read<bigint>(p, addresses.eph, erc20Abi, "balanceOf", [a]),
    read<bigint>(p, addresses.eph, erc20Abi, "allowance", [a, addresses.staking]),
    read<bigint>(p, addresses.eph, erc20Abi, "allowance", [a, addresses.bonds]),
    read<bigint>(p, addresses.staking, stakingAbi, "totalStakedOf", [a]),
    read<bigint>(p, addresses.bonds, bondsAbi, "totalBondedOf", [a]),
    read<readonly [bigint, bigint]>(p, addresses.staking, stakingAbi, "earned", [a]),
    read<bigint>(p, addresses.staking, stakingAbi, "positionCount", [a]),
    p.request({ method: "eth_getBlockByNumber", params: ["latest", false] }) as Promise<{ timestamp: string }>,
  ]);
  const positions: PositionView[] = [];
  for (let i = 0; i < Number(count); i++) {
    const r = await read<readonly [bigint, bigint, bigint, bigint, number, boolean]>(p, addresses.staking, stakingAbi, "positionAt", [a, BigInt(i)]);
    positions.push({ id: i, amount: r[0], tier: Number(r[4]) as LockTier, unlockTime: Number(r[3]), open: r[5] });
  }
  const bonds: BondView[] = [];
  for (const role of ROLES) {
    const [active, unbonding, at, min, isActive] = await Promise.all([
      read<bigint>(p, addresses.bonds, bondsAbi, "activeBondOf", [a, role.id]),
      read<bigint>(p, addresses.bonds, bondsAbi, "unbondingOf", [a, role.id]),
      read<bigint>(p, addresses.bonds, bondsAbi, "unbondAvailableAt", [a, role.id]),
      read<bigint>(p, addresses.bonds, bondsAbi, "minBondOf", [role.id]),
      read<boolean>(p, addresses.bonds, bondsAbi, "isActiveOperator", [a, role.id]),
    ]);
    bonds.push({ active, unbonding, availableAt: Number(at), minBond: min, isActive });
  }
  const [slashed, feeEph, ethRes, claims, totalStaked, totalBonded, insBal, op, st, ins, score] = await Promise.all([
    read<bigint>(p, addresses.insurance, insuranceAbi, "totalSlashedEPH"),
    read<bigint>(p, addresses.insurance, insuranceAbi, "totalFeeReserveEPH"),
    read<bigint>(p, addresses.insurance, insuranceAbi, "totalEthReserve"),
    read<bigint>(p, addresses.insurance, insuranceAbi, "totalClaimsPaid"),
    read<bigint>(p, addresses.staking, stakingAbi, "totalStaked"),
    read<bigint>(p, addresses.bonds, bondsAbi, "totalBonded"),
    read<bigint>(p, addresses.insurance, insuranceAbi, "ephBalance"),
    read<number>(p, addresses.router, routerAbi, "operatorBps"),
    read<number>(p, addresses.router, routerAbi, "stakerBps"),
    read<number>(p, addresses.router, routerAbi, "insuranceBps"),
    read<bigint>(p, addresses.oracle, oracleAbi, "holderScore", [a]),
  ]);
  void insBal;
  return {
    now: Number(BigInt(block.timestamp)),
    balance,
    staked,
    bonded,
    score,
    earnedEth: earned[0],
    earnedEph: earned[1],
    allowanceStaking: allowS,
    allowanceBonds: allowB,
    positions,
    bonds,
    insuranceSlashed: slashed,
    insuranceFeeEph: feeEph,
    insuranceEth: ethRes,
    claimsPaid: claims,
    totalLocked: totalStaked + totalBonded + slashed + feeEph - claims,
    split: [Number(op) / 100, Number(st) / 100, Number(ins) / 100],
  };
}

async function refresh() {
  loadError = "";
  if (mode === "simulation") {
    view = simView();
  } else {
    try {
      view = await walletView();
    } catch (e) {
      view = null;
      loadError = "Could not read contracts: " + ((e as Error).message || "unknown error");
    }
  }
  render();
}

function saveSim() {
  store.set(LS.sim, serializeSim(sim));
}

function record(action: string, detail: string) {
  history = appendConfirmed(history, {
    id: Date.now().toString(36) + Math.random().toString(36).slice(2, 8),
    action,
    detail,
    time: Math.floor(Date.now() / 1000),
    mode,
  });
  store.set(LS.history, JSON.stringify(history));
}

// ------------------------------------------------------------------ actions

type Step = { kind: "approve" | "submit"; run: () => Promise<void> };

async function runFlow(key: string, steps: Step[], action: string, detail: string) {
  flows[key] = { status: "Ready" };
  try {
    for (const s of steps) {
      setFlow(key, s.kind === "approve" ? "Approving" : "Submitting");
      render();
      await s.run();
    }
    setFlow(key, "Confirmed");
    record(action, detail);
  } catch (e) {
    setFlow(key, "Failed", (e as Error).message?.slice(0, 140));
  }
  if (mode === "simulation") saveSim();
  await refresh();
}

async function walletSend(to: string, abi: readonly unknown[], fn: string, args: unknown[]) {
  const p = injected();
  if (!p || !account) throw new Error("Wallet not connected");
  await send(p, account, to, abi as never, fn, args);
}

const MAX = (1n << 256n) - 1n;

async function doStake() {
  const amount = parseAmount(inputs.stakeAmount);
  if (amount === null) return;
  const tier = Number(inputs.stakeTier) as LockTier;
  const steps: Step[] = [];
  if ((view?.allowanceStaking ?? 0n) < amount) {
    steps.push({ kind: "approve", run: async () => (mode === "simulation" ? simApprove(sim, "staking") : walletSend(addresses.eph, erc20Abi, "approve", [addresses.staking, MAX])) });
  }
  steps.push({ kind: "submit", run: async () => (mode === "simulation" ? void simStake(sim, amount, tier) : walletSend(addresses.staking, stakingAbi, "stake", [amount, tier])) });
  await runFlow("stake", steps, "Stake", formatAmount(amount) + " $EPH, " + LOCK_TIERS[tier].label);
}

async function doUnstake(id: number) {
  await runFlow("unstake" + id, [{ kind: "submit", run: async () => (mode === "simulation" ? simUnstake(sim, id) : walletSend(addresses.staking, stakingAbi, "unstake", [BigInt(id)])) }], "Unstake", "Position " + id);
}

async function doClaim() {
  await runFlow("claim", [{ kind: "submit", run: async () => { if (mode === "simulation") simClaim(sim); else await walletSend(addresses.staking, stakingAbi, "claimRewards", []); } }], "Claim rewards", "ETH and $EPH fee yield");
}

async function doBond(role: RoleId) {
  const amount = parseAmount(inputs["bond" + role]);
  if (amount === null) return;
  const steps: Step[] = [];
  if ((view?.allowanceBonds ?? 0n) < amount) {
    steps.push({ kind: "approve", run: async () => (mode === "simulation" ? simApprove(sim, "bonds") : walletSend(addresses.eph, erc20Abi, "approve", [addresses.bonds, MAX])) });
  }
  steps.push({ kind: "submit", run: async () => (mode === "simulation" ? simBond(sim, role, amount) : walletSend(addresses.bonds, bondsAbi, "bond", [role, amount])) });
  await runFlow("bond" + role, steps, "Bond", formatAmount(amount) + " $EPH, " + ROLES[role].name);
}

async function doRequestUnbond(role: RoleId) {
  const active = view?.bonds[role].active ?? 0n;
  await runFlow("bond" + role, [{ kind: "submit", run: async () => (mode === "simulation" ? simRequestUnbond(sim, role) : walletSend(addresses.bonds, bondsAbi, "requestUnbond", [role, active])) }], "Request unbond", ROLES[role].name);
}

async function doCompleteUnbond(role: RoleId) {
  await runFlow("bond" + role, [{ kind: "submit", run: async () => { if (mode === "simulation") simCompleteUnbond(sim, role); else await walletSend(addresses.bonds, bondsAbi, "completeUnbond", [role]); } }], "Complete unbond", ROLES[role].name);
}

async function connectWallet() {
  const p = injected();
  if (!p) {
    loadError = "No EIP-1193 wallet found. Use Simulation mode or install a wallet.";
    render();
    return;
  }
  try {
    const accounts = (await p.request({ method: "eth_requestAccounts" })) as string[];
    account = accounts[0] ?? null;
    chainId = Number(BigInt((await p.request({ method: "eth_chainId" })) as string));
    mode = "wallet";
    store.set(LS.mode, mode);
  } catch (e) {
    loadError = "Wallet connection failed: " + ((e as Error).message || "");
  }
  await refresh();
}

// ------------------------------------------------------------------ render

function tierBadge(score: bigint): string {
  const q = quotaFor(score);
  return '<span class="badge">Tier ' + q.tier + ": " + q.name + "</span>";
}

function overview(v: View): string {
  const q = quotaFor(v.score);
  const progress = q.nextTierAt ? Number((v.score * 100n) / q.nextTierAt) : 100;
  return (
    "<h2>Overview</h2><div class=\"grid\">" +
    card("Wallet $EPH", formatAmount(v.balance), mode === "simulation" ? "Simulation balance" : esc(account ?? "")) +
    card("Staked $EPH", formatAmount(v.staked), v.positions.filter((p) => p.open).length + " open positions") +
    card("Bonded $EPH", formatAmount(v.bonded), "Operator bonds across 5 roles") +
    '<div class="card"><h3>Holder Tier</h3><div>' + tierBadge(v.score) + '</div><div class="sub">Score: ' + formatAmount(v.score) + " $EPH (staked + bonded)</div></div>" +
    '<div class="card"><h3>Fee discount and quota</h3><div class="big">' + q.discountBps / 100 + '% discount</div><div class="sub">' +
    q.pirQueriesPerDay.toLocaleString("en-US") + " PIR queries/day, " + esc(q.lane) + '</div><div class="bar"><div style="width:' + Math.min(100, progress) + '%"></div></div><div class="sub">' +
    (q.nextTierAt ? formatAmount(q.nextTierAt - v.score) + " $EPH more to next tier" : "Top tier reached") + "</div></div>" +
    card("Claimable rewards", formatEth(v.earnedEth) + " ETH", formatAmount(v.earnedEph) + " $EPH") +
    card("Total locked $EPH", formatAmount(v.totalLocked), "Staked + bonded + insurance reserve") +
    '<div class="card"><h3>Supply policy</h3><div><span class="badge zero">' + ZERO_REDUCTION_BADGE + "</span></div><div class=\"sub\">Slashed bonds move to the insurance reserve. Nothing leaves supply.</div></div>" +
    "</div>" + historyHtml()
  );
}

function card(title: string, big: string, sub: string): string {
  return '<div class="card"><h3>' + esc(title) + '</h3><div class="big">' + esc(big) + '</div><div class="sub">' + sub + "</div></div>";
}

function historyHtml(): string {
  if (history.length === 0) return '<div class="card" style="margin-top:14px"><h3>Confirmed activity</h3><div class="sub">No confirmed actions yet.</div></div>';
  return (
    '<div class="card" style="margin-top:14px"><h3>Confirmed activity</h3><table><tr><th>Action</th><th>Detail</th><th>Mode</th><th>Time</th></tr>' +
    history.map((h) => "<tr><td>" + esc(h.action) + "</td><td>" + esc(h.detail) + "</td><td>" + esc(h.mode) + "</td><td>" + esc(fmtTime(h.time)) + "</td></tr>").join("") +
    "</table></div>"
  );
}

function stakeTab(v: View): string {
  const amount = parseAmount(inputs.stakeAmount);
  const tier = Number(inputs.stakeTier) as LockTier;
  const needsApproval = amount !== null && v.allowanceStaking < amount;
  const reason = stakeReason(ctx(), { amount, balance: v.balance, allowance: v.allowanceStaking, needsApproval: false });
  const projected = v.score + (amount && amount > 0n && amount <= v.balance ? amount : 0n);
  const q = quotaFor(projected);
  const rows = v.positions
    .map((p) => {
      const r = unstakeReason(ctx(), p.open, p.unlockTime, v.now);
      return (
        "<tr><td>" + p.id + "</td><td>" + formatAmount(p.amount) + "</td><td>" + LOCK_TIERS[p.tier].label + "</td><td>" +
        (p.open ? countdown(p.unlockTime, v.now) : "Closed") + "</td><td>" + button("unstake-" + p.id, "Unstake", p.open ? r : "Position already closed", "secondary") + flowHtml("unstake" + p.id) + "</td></tr>"
      );
    })
    .join("");
  const claimR = claimReason(ctx(), v.earnedEth, v.earnedEph);
  return (
    "<h2>Stake and Earn</h2><div class=\"card\"><div class=\"row\">" +
    '<div class="field"><label for="stakeAmount">Amount ($EPH)</label><input id="stakeAmount" inputmode="decimal" value="' + esc(inputs.stakeAmount) + '" placeholder="0.0"></div>' +
    '<div class="field"><label for="stakeTier">Lock tier</label><select id="stakeTier">' +
    LOCK_TIERS.map((t) => '<option value="' + t.id + '"' + (t.id === tier ? " selected" : "") + ">" + t.label + "</option>").join("") +
    "</select></div>" +
    button("stakeBtn", needsApproval ? "Approve and Stake" : "Stake $EPH", reason) +
    '</div><div class="sub">Preview: weight ' + LOCK_TIERS[tier].weightBps / 10_000 + "x, lock " + LOCK_TIERS[tier].days + " days. Projected tier after stake: Tier " + q.tier + " " + q.name + " (" + q.discountBps / 100 + "% discount).</div>" +
    flowHtml("stake") + "</div>" +
    '<div class="card" style="margin-top:14px"><h3>Rewards</h3><div class="big">' + formatEth(v.earnedEth) + " ETH + " + formatAmount(v.earnedEph) + ' $EPH</div><div class="row">' +
    button("claimBtn", "Claim Rewards", claimR) + "</div>" + flowHtml("claim") + "</div>" +
    '<div class="card" style="margin-top:14px"><h3>Active positions</h3>' +
    (v.positions.length ? "<table><tr><th>#</th><th>Amount</th><th>Tier</th><th>Lock</th><th>Action</th></tr>" + rows + "</table>" : '<div class="sub">No positions yet.</div>') +
    "</div>"
  );
}

function calcTab(): string {
  const amount = parseAmount(inputs.calcAmount) ?? 0n;
  const ops = Number(inputs.calcOps) || 0;
  const fee = parseAmount(inputs.calcFee) ?? 0n;
  const q = quotaFor(amount);
  const savings = monthlySavings(amount, ops, fee);
  return (
    "<h2>Quota and Savings Calculator</h2><div class=\"card\">" +
    '<div class="field"><label for="calcSlider">Held $EPH (staked + bonded): <b>' + formatAmount(amount) + '</b></label><input type="range" id="calcSlider" min="0" max="150000" step="100" value="' + Number(amount / EPH > 150000n ? 150000n : amount / EPH) + '"></div>' +
    '<div class="row"><div class="field"><label for="calcAmount">Exact $EPH</label><input id="calcAmount" value="' + esc(inputs.calcAmount) + '"></div>' +
    '<div class="field"><label for="calcOps">Relayed operations per day</label><input id="calcOps" value="' + esc(inputs.calcOps) + '"></div>' +
    '<div class="field"><label for="calcFee">Base relayer fee per operation ($EPH)</label><input id="calcFee" value="' + esc(inputs.calcFee) + '"></div></div>' +
    '<div class="grid" style="margin-top:14px">' +
    '<div class="card"><h3>Tier</h3><div>' + tierBadge(amount) + "</div></div>" +
    card("Relayer fee discount", q.discountBps / 100 + "%", q.tier === 3 ? "0-fee relayer" : "Applied to the base fee") +
    card("PIR queries per day", q.pirQueriesPerDay.toLocaleString("en-US"), "Daily quota") +
    card("Inclusion priority", q.lane, "FOCIL/8141 lane") +
    card("Estimated monthly savings", formatAmount(savings) + " $EPH", ops + " operations/day for 30 days") +
    "</div>" +
    '<table><tr><th>Tier</th><th>Minimum $EPH</th><th>Discount</th><th>PIR/day</th><th>Priority</th></tr>' +
    [0, 1, 2, 3].map((t) => { const qq = quotaFor([0n, 2_000n * EPH, 10_000n * EPH, 100_000n * EPH][t]); return "<tr><td>Tier " + t + " " + TIER_NAMES[t] + "</td><td>" + formatAmount([0n, 2_000n * EPH, 10_000n * EPH, 100_000n * EPH][t]) + "</td><td>" + qq.discountBps / 100 + "%</td><td>" + qq.pirQueriesPerDay.toLocaleString("en-US") + "</td><td>" + qq.lane + "</td></tr>"; }).join("") +
    "</table></div>"
  );
}

function bondsTab(v: View): string {
  return (
    "<h2>Operator Bonds</h2><div class=\"notice\">Slashing notice: 100% of any slashed operator bond is transferred to the EphInsuranceReserveVault. Slashed $EPH stays in supply and backs griefing compensation claims.</div>" +
    '<div class="grid" style="margin-top:14px">' +
    ROLES.map((role) => {
      const b = v.bonds[role.id];
      const amount = parseAmount(inputs["bond" + role.id]);
      const br = bondReason(ctx(), { amount, balance: v.balance }, b.unbonding !== 0n);
      const rr = requestUnbondReason(ctx(), b.active, b.unbonding !== 0n);
      const cr = completeUnbondReason(ctx(), b.unbonding, b.availableAt, v.now);
      const needsApproval = amount !== null && v.allowanceBonds < amount;
      return (
        '<div class="card"><h3>' + esc(role.name) + '</h3><div class="sub">' + esc(role.detail) + '</div><div class="big" style="margin-top:6px">' + formatAmount(b.active) + ' $EPH</div>' +
        '<div class="sub">Minimum ' + formatAmount(b.minBond) + " $EPH. " + (b.isActive ? "Active operator" : "Not active") + "</div>" +
        (b.unbonding ? '<div class="sub">Unbonding ' + formatAmount(b.unbonding) + " $EPH: " + countdown(b.availableAt, v.now) + "</div>" : "") +
        '<div class="field" style="margin-top:8px"><label for="bondAmount' + role.id + '">Bond amount</label><input id="bondAmount' + role.id + '" data-role="' + role.id + '" value="' + esc(inputs["bond" + role.id]) + '" placeholder="' + formatAmount(role.minBond) + '"></div>' +
        '<div class="row">' + button("bond-" + role.id, needsApproval ? "Approve and Bond" : "Bond", br) + button("requnbond-" + role.id, "Request Unbond", rr, "secondary") + button("compunbond-" + role.id, "Complete Unbond", cr, "secondary") +
        (mode === "simulation" ? button("slash-" + role.id, "Simulate 10% slash", b.active + b.unbonding === 0n ? "No bond to slash for this role" : null, "secondary") : "") +
        "</div>" + flowHtml("bond" + role.id) + "</div>"
      );
    }).join("") +
    "</div>"
  );
}

function insuranceTab(v: View): string {
  const [op, st, ins] = v.split;
  return (
    "<h2>Insurance and Transparency</h2><div class=\"grid\">" +
    card("Slashed $EPH received", formatAmount(v.insuranceSlashed), "100% of slashed operator bonds") +
    card("Fee reserve $EPH", formatAmount(v.insuranceFeeEph), "10% insurance share of $EPH fees") +
    card("ETH reserve", formatEth(v.insuranceEth) + " ETH", "10% insurance share of ETH fees") +
    card("Claims paid", formatAmount(v.claimsPaid) + " $EPH", "Guardian queued, 2 day timelock, max 10% per claim") +
    "</div>" +
    '<div class="card" style="margin-top:14px"><h3>EphFeeRouter split</h3><div class="split"><div style="width:' + op + '%;background:#6ea8ff">' + op + '% operators</div><div style="width:' + st + '%;background:#3ecf8e">' + st + '% stakers</div><div style="width:' + ins + '%;background:#f0b44c">' + ins + '% insurance</div></div>' +
    '<div><span class="badge zero">' + ZERO_REDUCTION_BADGE + '</span></div><div class="sub">operatorBps + stakerBps + insuranceBps = 10,000. The supply reduction share is fixed at 0.</div></div>' +
    '<div class="card" style="margin-top:14px"><h3>$EPH token</h3><div class="sub">Mainnet: <a href="https://etherscan.io/token/' + EPH_MAINNET + '" target="_blank" rel="noopener noreferrer">Etherscan</a> and <a href="https://repo.sourcify.dev/contracts/full_match/1/' + EPH_MAINNET + '/" target="_blank" rel="noopener noreferrer">Sourcify</a> for ' + EPH_MAINNET + "</div></div>" +
    '<div class="card" style="margin-top:14px"><h3>What proofs and tests do not cover</h3><ul>' +
    "<li>Foundry unit, fuzz and invariant tests and Slither run against MockEPH on a local EVM. They do not prove behaviour of the deployed mainnet $EPH token if it differs from a standard ERC-20.</li>" +
    "<li>Tests do not cover governance or guardian key compromise, slasher misbehaviour, or off-chain evidence quality used to justify a slash.</li>" +
    "<li>Holder tiers are computed from staked and bonded balances only. They do not measure wallet balances held outside these contracts.</li>" +
    "<li>Fee yield depends on real protocol fee inflow. Tests do not guarantee any yield level.</li>" +
    "<li>Simulation mode is an in-browser model of the contracts, not a chain execution.</li>" +
    "<li>No third party review of these contracts is claimed.</li>" +
    "</ul></div>"
  );
}

function configHtml(): string {
  if (mode !== "wallet") return "";
  const fields: (keyof Addresses)[] = ["eph", "staking", "bonds", "insurance", "router", "oracle"];
  return (
    '<div class="card config" style="margin-bottom:14px"><h3>Contract addresses</h3><div class="sub">Paste the addresses printed by scripts/run-local-anvil-demo.sh for Local Anvil. Reads and writes go only through the connected wallet.</div><div class="row">' +
    fields.map((f) => '<div class="field"><label for="addr-' + f + '">' + f + '</label><input id="addr-' + f + '" data-addr="' + f + '" value="' + esc(addresses[f]) + '"></div>').join("") +
    "</div>" + (configured() ? "" : '<div class="reason">Contract addresses not set</div>') + (account ? "" : '<div class="reason">Wallet not connected</div>') +
    (account && chainId !== null && networkReason(ctx()) ? '<div class="reason">' + esc(networkReason(ctx())!) + "</div>" : "") +
    (loadError ? '<div class="reason">' + esc(loadError) + "</div>" : "") + "</div>"
  );
}

function render() {
  const active = document.activeElement as HTMLInputElement | null;
  const focusId = active?.id;
  const selStart = active && "selectionStart" in active ? active.selectionStart : null;
  const v = view;
  const tabs = [
    ["overview", "Overview"],
    ["stake", "Stake and Earn"],
    ["calc", "Quota and Savings"],
    ["bonds", "Operator Bonds"],
    ["insurance", "Insurance and Transparency"],
  ];
  let body = "";
  if (!v) {
    body = '<div class="card"><h3>Wallet mode</h3><div class="sub">Connect a wallet and set contract addresses to load live data, or switch to Simulation mode.</div>' +
      (tab === "calc" ? "" : "") + "</div>" + (tab === "calc" ? calcTab() : "") + (tab === "insurance" ? insuranceTab(emptyView()) : "");
  } else {
    body = tab === "overview" ? overview(v) : tab === "stake" ? stakeTab(v) : tab === "calc" ? calcTab() : tab === "bonds" ? bondsTab(v) : insuranceTab(v);
  }
  app.innerHTML =
    "<header><h1>$EPH Token Hub <small>Zero burn economic layer</small></h1><div class=\"modes\">" +
    '<button id="modeSim" class="' + (mode === "simulation" ? "" : "secondary") + '">Simulation mode</button>' +
    '<button id="modeWallet" class="' + (mode === "wallet" ? "" : "secondary") + '">' + (account ? "Wallet " + esc(account.slice(0, 6)) + "..." + esc(account.slice(-4)) : "Connect wallet") + "</button>" +
    (mode === "simulation"
      ? '<button id="simFees" class="secondary">Simulate fee inflow</button><button id="simDay" class="secondary">Advance 1 day</button><button id="simWeek" class="secondary">Advance 7 days</button><button id="simReset" class="secondary">Reset simulation</button>'
      : "") +
    "</div></header><nav>" +
    tabs.map(([id, label]) => '<button data-tab="' + id + '" class="' + (tab === id ? "active" : "") + '">' + label + "</button>").join("") +
    "</nav><main>" +
    (mode === "simulation" ? '<div class="notice" style="margin-bottom:14px">Interactive Simulation mode: actions run in a local model of the contracts and are saved in this browser. Nothing is sent to a network.</div>' : "") +
    configHtml() + body +
    '</main><footer>Sirius (@siriusthemaster). Offline single-file build. ' + ZERO_REDUCTION_BADGE + ".</footer>";
  bind();
  if (focusId) {
    const el = document.getElementById(focusId) as HTMLInputElement | null;
    if (el) {
      el.focus();
      try {
        if (selStart !== null) el.setSelectionRange(selStart, selStart);
      } catch {
        /* range inputs */
      }
    }
  }
}

function emptyView(): View {
  return {
    now: Math.floor(Date.now() / 1000), balance: 0n, staked: 0n, bonded: 0n, score: 0n, earnedEth: 0n, earnedEph: 0n,
    allowanceStaking: 0n, allowanceBonds: 0n, positions: [], bonds: ROLES.map((r) => ({ active: 0n, unbonding: 0n, availableAt: 0, minBond: r.minBond, isActive: false })),
    insuranceSlashed: 0n, insuranceFeeEph: 0n, insuranceEth: 0n, claimsPaid: 0n, totalLocked: 0n, split: [40, 50, 10],
  };
}

function on(id: string, fn: () => void) {
  const el = document.getElementById(id);
  if (el) el.addEventListener("click", fn);
}

function bind() {
  document.querySelectorAll<HTMLButtonElement>("nav button").forEach((b) =>
    b.addEventListener("click", () => {
      tab = b.dataset.tab!;
      render();
    }),
  );
  on("modeSim", () => {
    mode = "simulation";
    store.set(LS.mode, mode);
    void refresh();
  });
  on("modeWallet", () => void connectWallet());
  on("simFees", () => {
    simRouteFees(sim, 10_000n * EPH, 2n * EPH);
    saveSim();
    void refresh();
  });
  on("simDay", () => {
    sim.now = Math.max(sim.now, Math.floor(Date.now() / 1000)) + 86_400;
    saveSim();
    void refresh();
  });
  on("simWeek", () => {
    sim.now = Math.max(sim.now, Math.floor(Date.now() / 1000)) + 7 * 86_400;
    saveSim();
    void refresh();
  });
  on("simReset", () => {
    sim = newSimState();
    saveSim();
    void refresh();
  });
  const input = (id: string, key: string, rerender = true) => {
    const el = document.getElementById(id) as HTMLInputElement | null;
    if (el)
      el.addEventListener("input", () => {
        inputs[key] = el.value;
        if (rerender) render();
      });
  };
  input("stakeAmount", "stakeAmount");
  const tierSel = document.getElementById("stakeTier") as HTMLSelectElement | null;
  if (tierSel) tierSel.addEventListener("change", () => { inputs.stakeTier = tierSel.value; render(); });
  input("calcAmount", "calcAmount");
  input("calcOps", "calcOps");
  input("calcFee", "calcFee");
  const slider = document.getElementById("calcSlider") as HTMLInputElement | null;
  if (slider) slider.addEventListener("input", () => { inputs.calcAmount = slider.value; render(); });
  document.querySelectorAll<HTMLInputElement>("input[data-role]").forEach((el) =>
    el.addEventListener("input", () => {
      inputs["bond" + el.dataset.role] = el.value;
      render();
    }),
  );
  document.querySelectorAll<HTMLInputElement>("input[data-addr]").forEach((el) =>
    el.addEventListener("change", () => {
      addresses[el.dataset.addr as keyof Addresses] = el.value.trim();
      store.set(LS.addresses, JSON.stringify(addresses));
      void refresh();
    }),
  );
  on("stakeBtn", () => void doStake());
  on("claimBtn", () => void doClaim());
  for (const p of view?.positions ?? []) on("unstake-" + p.id, () => void doUnstake(p.id));
  for (const r of ROLES) {
    on("bond-" + r.id, () => void doBond(r.id));
    on("requnbond-" + r.id, () => void doRequestUnbond(r.id));
    on("compunbond-" + r.id, () => void doCompleteUnbond(r.id));
    on("slash-" + r.id, () => {
      try {
        const s = simSlash(sim, r.id);
        record("Simulated slash", formatAmount(s) + " $EPH to insurance, " + r.name);
        flows["bond" + r.id] = { status: "Confirmed" };
      } catch (e) {
        flows["bond" + r.id] = { status: "Failed", error: (e as Error).message };
      }
      saveSim();
      void refresh();
    });
  }
}

const provider = injected();
if (provider?.on) {
  provider.on("chainChanged", (...args: unknown[]) => {
    chainId = Number(BigInt(args[0] as string));
    void refresh();
  });
  provider.on("accountsChanged", (...args: unknown[]) => {
    const accs = args[0] as string[];
    account = accs && accs[0] ? accs[0] : null;
    void refresh();
  });
}

void refresh();
