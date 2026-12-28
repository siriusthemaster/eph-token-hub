// Pure, dependency-free logic shared by the UI and the Vitest suite.
// Mirrors the on-chain rules of the zero burn $EPH economic layer.

export const EPH = 10n ** 18n;
export const EPH_MAINNET = "0xc1A5D2A623C44408553Fe720570530e1710b9F46";
export const SUPPORTED_CHAINS = [1, 31337] as const;

export type LockTier = 0 | 1 | 2;
export const LOCK_TIERS: { id: LockTier; name: string; days: number; weightBps: number; label: string }[] = [
  { id: 0, name: "Flexible", days: 0, weightBps: 10_000, label: "Flexible 1.0x" },
  { id: 1, name: "90 days", days: 90, weightBps: 15_000, label: "90d 1.5x" },
  { id: 2, name: "365 days", days: 365, weightBps: 20_000, label: "365d 2.0x" },
];

export type RoleId = 0 | 1 | 2 | 3 | 4;
export const ROLES: { id: RoleId; name: string; minBond: bigint; detail: string }[] = [
  { id: 0, name: "8141/7702 Relayer", minBond: 5_000n * EPH, detail: "Submits EIP-8141 frames and EIP-7702 delegated transactions for users." },
  { id: 1, name: "PIR Node", minBond: 5_000n * EPH, detail: "Answers private information retrieval queries for stealth scanning." },
  { id: 2, name: "ZK Prover/ASP", minBond: 10_000n * EPH, detail: "Produces association set and innocence proofs." },
  { id: 3, name: "Keystore Sync", minBond: 5_000n * EPH, detail: "Relays keystore sync data between clients." },
  { id: 4, name: "XMSS Witness", minBond: 5_000n * EPH, detail: "Publishes XMSS signature witnesses." },
];

export const TIER_MIN = [0n, 2_000n * EPH, 10_000n * EPH, 100_000n * EPH];
export const TIER_NAMES = ["Standard", "Builder", "Wallet", "Swarm"];
export const TIER_DISCOUNT_BPS = [0, 2_500, 6_000, 10_000];
export const TIER_PIR = [50, 500, 5_000, 50_000];
export const TIER_LANES = [
  "Standard inclusion",
  "Priority lane",
  "High-priority FOCIL/8141 lane",
  "Top FOCIL/8141 priority",
];

export function tierForAmount(score: bigint): 0 | 1 | 2 | 3 {
  if (score >= TIER_MIN[3]) return 3;
  if (score >= TIER_MIN[2]) return 2;
  if (score >= TIER_MIN[1]) return 1;
  return 0;
}

export function quoteFee(score: bigint, baseFee: bigint) {
  const tier = tierForAmount(score);
  const discountBps = TIER_DISCOUNT_BPS[tier];
  const netFee = baseFee - (baseFee * BigInt(discountBps)) / 10_000n;
  return { netFee, discountBps, tier };
}

export function quotaFor(score: bigint) {
  const tier = tierForAmount(score);
  return {
    tier,
    name: TIER_NAMES[tier],
    discountBps: TIER_DISCOUNT_BPS[tier],
    pirQueriesPerDay: TIER_PIR[tier],
    lane: TIER_LANES[tier],
    nextTierAt: tier < 3 ? TIER_MIN[tier + 1] : null,
  };
}

/** Monthly savings estimate: operations per day * 30 * base fee * discount. */
export function monthlySavings(score: bigint, opsPerDay: number, baseFee: bigint): bigint {
  const { discountBps } = quoteFee(score, baseFee);
  return (BigInt(Math.max(0, Math.floor(opsPerDay))) * 30n * baseFee * BigInt(discountBps)) / 10_000n;
}

export function splitFees(amount: bigint) {
  const operator = (amount * 4_000n) / 10_000n;
  const stakers = (amount * 5_000n) / 10_000n;
  const insurance = amount - operator - stakers;
  return { operator, stakers, insurance, supplyReduction: 0n };
}

// ---------------------------------------------------------------- amounts

export function parseAmount(input: string): bigint | null {
  const s = input.trim().replace(/,/g, "");
  if (!/^\d*(\.\d*)?$/.test(s) || s === "" || s === ".") return null;
  const [whole, frac = ""] = s.split(".");
  if (frac.length > 18) return null;
  return BigInt(whole || "0") * EPH + BigInt((frac + "0".repeat(18)).slice(0, 18));
}

export function formatAmount(value: bigint, maxFrac = 4): string {
  const neg = value < 0n;
  const v = neg ? -value : value;
  const whole = v / EPH;
  const frac = (v % EPH).toString().padStart(18, "0").slice(0, maxFrac).replace(/0+$/, "");
  const w = whole.toString().replace(/\B(?=(\d{3})+(?!\d))/g, ",");
  return (neg ? "-" : "") + w + (frac ? "." + frac : "");
}

export function formatEth(value: bigint): string {
  return formatAmount(value, 6);
}

// ------------------------------------------------------- disabled reasons

export interface ActionContext {
  connected: boolean;
  chainId: number | null;
  simulation: boolean;
}

export function networkReason(ctx: ActionContext): string | null {
  if (ctx.simulation) return null;
  if (!ctx.connected) return "Wallet not connected";
  if (ctx.chainId === null || !SUPPORTED_CHAINS.includes(ctx.chainId as 1 | 31337)) {
    return "Wrong network: switch to Ethereum Mainnet or Local Anvil";
  }
  return null;
}

export interface AmountCheck {
  amount: bigint | null;
  balance: bigint;
  allowance?: bigint;
  needsApproval?: boolean;
}

export function amountReason(c: AmountCheck): string | null {
  if (c.amount === null) return "Enter an amount";
  if (c.amount <= 0n) return "Amount must be greater than 0";
  if (c.amount > c.balance) return "Insufficient $EPH balance";
  if (c.needsApproval && c.allowance !== undefined && c.allowance < c.amount) return "Approval needed";
  return null;
}

export function stakeReason(ctx: ActionContext, c: AmountCheck): string | null {
  return networkReason(ctx) ?? amountReason(c);
}

export function unstakeReason(ctx: ActionContext, open: boolean, unlockTime: number, now: number): string | null {
  const n = networkReason(ctx);
  if (n) return n;
  if (!open) return "Position already closed";
  if (now < unlockTime) return "Lock not expired";
  return null;
}

export function claimReason(ctx: ActionContext, ethReward: bigint, ephReward: bigint): string | null {
  const n = networkReason(ctx);
  if (n) return n;
  if (ethReward === 0n && ephReward === 0n) return "Nothing to claim";
  return null;
}

export function bondReason(ctx: ActionContext, c: AmountCheck, unbondPending: boolean): string | null {
  const n = networkReason(ctx) ?? amountReason(c);
  if (n) return n;
  if (unbondPending) return "Unbond pending: complete it first";
  return null;
}

export function requestUnbondReason(ctx: ActionContext, activeBond: bigint, unbondPending: boolean): string | null {
  const n = networkReason(ctx);
  if (n) return n;
  if (unbondPending) return "Unbond already pending";
  if (activeBond === 0n) return "No active bond for this role";
  return null;
}

export function completeUnbondReason(ctx: ActionContext, unbonding: bigint, availableAt: number, now: number): string | null {
  const n = networkReason(ctx);
  if (n) return n;
  if (unbonding === 0n) return "No unbond requested";
  if (now < availableAt) return "7 day unbonding period not finished";
  return null;
}

// ------------------------------------------------ forward-only status line

export type FlowStatus = "Ready" | "Approving" | "Submitting" | "Confirmed" | "Failed";
const ORDER: Record<FlowStatus, number> = { Ready: 0, Approving: 1, Submitting: 2, Confirmed: 3, Failed: 3 };

/** Returns the next status only if it moves forward; otherwise keeps the current one. */
export function advanceStatus(current: FlowStatus, next: FlowStatus): FlowStatus {
  if (current === "Confirmed" || current === "Failed") {
    return next === "Ready" ? "Ready" : current;
  }
  if (next === "Failed") return "Failed";
  return ORDER[next] > ORDER[current] ? next : current;
}

export function statusText(status: FlowStatus, error?: string): string {
  if (status === "Failed") return "Failed: " + (error || "transaction was not confirmed");
  return status;
}

// ------------------------------------------------------- history (confirmed only)

export interface HistoryRow {
  id: string;
  action: string;
  detail: string;
  time: number;
  mode: "simulation" | "wallet";
  status: "Confirmed";
}

export function appendConfirmed(rows: HistoryRow[], row: Omit<HistoryRow, "status">): HistoryRow[] {
  return [{ ...row, status: "Confirmed" as const }, ...rows].slice(0, 50);
}

export function loadHistory(raw: string | null): HistoryRow[] {
  if (!raw) return [];
  try {
    const parsed = JSON.parse(raw);
    if (!Array.isArray(parsed)) return [];
    return parsed.filter(
      (r) => r && r.status === "Confirmed" && typeof r.id === "string" && typeof r.action === "string",
    );
  } catch {
    return [];
  }
}

// ------------------------------------------------------- zero supply reduction UI invariant

export const ZERO_REDUCTION_BADGE = "0% Burn / 100% Real Yield & Collateral";

/** UI invariant: no fee split row may show a supply reduction share. */
export function splitRowsAreZeroReduction(): boolean {
  const s = splitFees(10n ** 24n);
  return s.supplyReduction === 0n && s.operator + s.stakers + s.insurance === 10n ** 24n;
}
