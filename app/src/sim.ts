// In-browser simulation of the zero burn $EPH economic layer.
// Uses the same rules, tiers, splits and timers as the Solidity contracts so the
// hub can be clicked through before any deployment. No network access.
import { EPH, LOCK_TIERS, ROLES, splitFees, tierForAmount, type LockTier, type RoleId } from "./model";

const ACC = 10n ** 27n;
const DAY = 86_400;

export interface SimPosition {
  id: number;
  amount: bigint;
  weight: bigint;
  tier: LockTier;
  startTime: number;
  unlockTime: number;
  open: boolean;
}

export interface SimBond {
  active: bigint;
  unbonding: bigint;
  availableAt: number;
}

export interface SimState {
  now: number;
  wallet: bigint;
  totalSupply: bigint;
  positions: SimPosition[];
  bonds: SimBond[];
  totalWeight: bigint;
  accEth: bigint;
  accEph: bigint;
  ethPaid: bigint;
  ephPaid: bigint;
  ethAccrued: bigint;
  ephAccrued: bigint;
  undistributedEth: bigint;
  undistributedEph: bigint;
  notifiedEth: bigint;
  notifiedEph: bigint;
  insuranceSlashed: bigint;
  insuranceFeeEph: bigint;
  insuranceEth: bigint;
  claimsPaid: bigint;
  operatorPoolEth: bigint;
  operatorPoolEph: bigint;
  routedEth: bigint;
  routedEph: bigint;
  allowanceStaking: bigint;
  allowanceBonds: bigint;
}

export function newSimState(now = Math.floor(Date.now() / 1000)): SimState {
  return {
    now,
    wallet: 250_000n * EPH,
    totalSupply: 1_000_000_000n * EPH,
    positions: [],
    bonds: ROLES.map(() => ({ active: 0n, unbonding: 0n, availableAt: 0 })),
    totalWeight: 0n,
    accEth: 0n,
    accEph: 0n,
    ethPaid: 0n,
    ephPaid: 0n,
    ethAccrued: 0n,
    ephAccrued: 0n,
    undistributedEth: 0n,
    undistributedEph: 0n,
    notifiedEth: 0n,
    notifiedEph: 0n,
    insuranceSlashed: 0n,
    insuranceFeeEph: 0n,
    insuranceEth: 0n,
    claimsPaid: 0n,
    operatorPoolEth: 0n,
    operatorPoolEph: 0n,
    routedEth: 0n,
    routedEph: 0n,
    allowanceStaking: 0n,
    allowanceBonds: 0n,
  };
}

function weightOf(s: SimState): bigint {
  return s.positions.reduce((a, p) => a + (p.open ? p.weight : 0n), 0n);
}

function accrue(s: SimState) {
  const w = weightOf(s);
  s.ethAccrued += (w * (s.accEth - s.ethPaid)) / ACC;
  s.ephAccrued += (w * (s.accEph - s.ephPaid)) / ACC;
  s.ethPaid = s.accEth;
  s.ephPaid = s.accEph;
}

function release(s: SimState) {
  if (s.totalWeight === 0n) return;
  if (s.undistributedEth !== 0n) {
    s.accEth += (s.undistributedEth * ACC) / s.totalWeight;
    s.undistributedEth = 0n;
  }
  if (s.undistributedEph !== 0n) {
    s.accEph += (s.undistributedEph * ACC) / s.totalWeight;
    s.undistributedEph = 0n;
  }
}

export function simApprove(s: SimState, spender: "staking" | "bonds") {
  if (spender === "staking") s.allowanceStaking = (1n << 256n) - 1n;
  else s.allowanceBonds = (1n << 256n) - 1n;
}

export function simStake(s: SimState, amount: bigint, tier: LockTier) {
  if (amount <= 0n) throw new Error("Amount must be greater than 0");
  if (amount > s.wallet) throw new Error("Insufficient $EPH balance");
  if (s.allowanceStaking < amount) throw new Error("Approval needed");
  accrue(s);
  s.wallet -= amount;
  const t = LOCK_TIERS[tier];
  const weight = (amount * BigInt(t.weightBps)) / 10_000n;
  const id = s.positions.length;
  s.positions.push({
    id,
    amount,
    weight,
    tier,
    startTime: s.now,
    unlockTime: s.now + t.days * DAY,
    open: true,
  });
  s.totalWeight += weight;
  release(s);
  return id;
}

export function simUnstake(s: SimState, id: number) {
  const p = s.positions[id];
  if (!p || !p.open) throw new Error("Position already closed");
  if (s.now < p.unlockTime) throw new Error("Lock not expired");
  accrue(s);
  p.open = false;
  s.totalWeight -= p.weight;
  s.wallet += p.amount;
}

export function simEarned(s: SimState) {
  const w = weightOf(s);
  return {
    eth: s.ethAccrued + (w * (s.accEth - s.ethPaid)) / ACC,
    eph: s.ephAccrued + (w * (s.accEph - s.ephPaid)) / ACC,
  };
}

export function simClaim(s: SimState) {
  accrue(s);
  const eth = s.ethAccrued;
  const eph = s.ephAccrued;
  if (eth === 0n && eph === 0n) throw new Error("Nothing to claim");
  s.ethAccrued = 0n;
  s.ephAccrued = 0n;
  s.wallet += eph;
  return { eth, eph };
}

export function simStaked(s: SimState): bigint {
  return s.positions.reduce((a, p) => a + (p.open ? p.amount : 0n), 0n);
}

export function simBonded(s: SimState): bigint {
  return s.bonds.reduce((a, b) => a + b.active + b.unbonding, 0n);
}

export function simBond(s: SimState, role: RoleId, amount: bigint) {
  if (amount <= 0n) throw new Error("Amount must be greater than 0");
  if (amount > s.wallet) throw new Error("Insufficient $EPH balance");
  if (s.allowanceBonds < amount) throw new Error("Approval needed");
  if (s.bonds[role].unbonding !== 0n) throw new Error("Unbond pending: complete it first");
  s.wallet -= amount;
  s.bonds[role].active += amount;
}

export function simRequestUnbond(s: SimState, role: RoleId) {
  const b = s.bonds[role];
  if (b.unbonding !== 0n) throw new Error("Unbond already pending");
  if (b.active === 0n) throw new Error("No active bond for this role");
  b.unbonding = b.active;
  b.active = 0n;
  b.availableAt = s.now + 7 * DAY;
}

export function simCompleteUnbond(s: SimState, role: RoleId) {
  const b = s.bonds[role];
  if (b.unbonding === 0n) throw new Error("No unbond requested");
  if (s.now < b.availableAt) throw new Error("7 day unbonding period not finished");
  s.wallet += b.unbonding;
  b.unbonding = 0n;
  b.availableAt = 0;
}

/** Demo slashing: 10% of a role bond, 100% routed to the insurance reserve. */
export function simSlash(s: SimState, role: RoleId, bps = 1_000) {
  const b = s.bonds[role];
  const total = b.active + b.unbonding;
  const slashed = (total * BigInt(bps)) / 10_000n;
  if (slashed === 0n) throw new Error("No bond to slash for this role");
  const fromActive = slashed > b.active ? b.active : slashed;
  b.active -= fromActive;
  b.unbonding -= slashed - fromActive;
  s.insuranceSlashed += slashed;
  return slashed;
}

/** Simulates protocol fee inflow routed 40/50/10. Other stakers are represented by a background weight. */
export function simRouteFees(s: SimState, ephFees: bigint, ethFees: bigint) {
  const supplyBefore = s.totalSupply;
  const e = splitFees(ephFees);
  const t = splitFees(ethFees);
  s.operatorPoolEph += e.operator;
  s.operatorPoolEth += t.operator;
  s.insuranceFeeEph += e.insurance;
  s.insuranceEth += t.insurance;
  s.routedEph += ephFees;
  s.routedEth += ethFees;
  s.notifiedEph += e.stakers;
  s.notifiedEth += t.stakers;
  if (s.totalWeight === 0n) {
    s.undistributedEph += e.stakers;
    s.undistributedEth += t.stakers;
  } else {
    s.accEph += (e.stakers * ACC) / s.totalWeight;
    s.accEth += (t.stakers * ACC) / s.totalWeight;
  }
  if (s.totalSupply !== supplyBefore) throw new Error("supply changed");
}

export function simScore(s: SimState): bigint {
  return simStaked(s) + simBonded(s);
}

export function simTier(s: SimState) {
  return tierForAmount(simScore(s));
}

export function serializeSim(s: SimState): string {
  return JSON.stringify(s, (_k, v) => (typeof v === "bigint" ? v.toString() + "n" : v));
}

export function deserializeSim(raw: string | null): SimState | null {
  if (!raw) return null;
  try {
    const obj = JSON.parse(raw, (_k, v) => (typeof v === "string" && /^-?\d+n$/.test(v) ? BigInt(v.slice(0, -1)) : v));
    if (typeof obj !== "object" || obj === null || !Array.isArray(obj.positions)) return null;
    return obj as SimState;
  } catch {
    return null;
  }
}
