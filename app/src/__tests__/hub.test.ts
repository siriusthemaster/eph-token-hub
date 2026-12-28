import { describe, expect, it } from "vitest";
import {
  EPH,
  ZERO_REDUCTION_BADGE,
  advanceStatus,
  appendConfirmed,
  bondReason,
  claimReason,
  completeUnbondReason,
  formatAmount,
  loadHistory,
  monthlySavings,
  networkReason,
  parseAmount,
  quotaFor,
  requestUnbondReason,
  splitFees,
  splitRowsAreZeroReduction,
  stakeReason,
  tierForAmount,
  unstakeReason,
  quoteFee,
  type FlowStatus,
} from "../model";
import {
  newSimState,
  simApprove,
  simBond,
  simClaim,
  simEarned,
  simRequestUnbond,
  simRouteFees,
  simScore,
  simSlash,
  simStake,
  simStaked,
  simUnstake,
  serializeSim,
  deserializeSim,
} from "../sim";

const sim = { connected: false, chainId: null, simulation: true };

describe("tier and quota math", () => {
  it("maps thresholds exactly", () => {
    expect(tierForAmount(0n)).toBe(0);
    expect(tierForAmount(1_999n * EPH)).toBe(0);
    expect(tierForAmount(2_000n * EPH)).toBe(1);
    expect(tierForAmount(9_999n * EPH)).toBe(1);
    expect(tierForAmount(10_000n * EPH)).toBe(2);
    expect(tierForAmount(99_999n * EPH)).toBe(2);
    expect(tierForAmount(100_000n * EPH)).toBe(3);
  });

  it("returns discounts, PIR quotas and lanes per tier", () => {
    expect(quotaFor(0n)).toMatchObject({ discountBps: 0, pirQueriesPerDay: 50 });
    expect(quotaFor(2_000n * EPH)).toMatchObject({ discountBps: 2_500, pirQueriesPerDay: 500 });
    expect(quotaFor(10_000n * EPH)).toMatchObject({ discountBps: 6_000, pirQueriesPerDay: 5_000 });
    expect(quotaFor(100_000n * EPH)).toMatchObject({ discountBps: 10_000, pirQueriesPerDay: 50_000 });
    expect(quoteFee(100_000n * EPH, EPH).netFee).toBe(0n);
    expect(quoteFee(10_000n * EPH, EPH).netFee).toBe((EPH * 4_000n) / 10_000n);
  });

  it("is monotonic in held amount", () => {
    let prevTier = 0;
    let prevDiscount = 0;
    for (let i = 0; i <= 150_000; i += 500) {
      const q = quotaFor(BigInt(i) * EPH);
      expect(q.tier).toBeGreaterThanOrEqual(prevTier);
      expect(q.discountBps).toBeGreaterThanOrEqual(prevDiscount);
      prevTier = q.tier;
      prevDiscount = q.discountBps;
    }
  });

  it("estimates monthly savings", () => {
    // 100 ops/day * 30 * 1 EPH * 60% = 1800 EPH
    expect(monthlySavings(10_000n * EPH, 100, EPH)).toBe(1_800n * EPH);
    expect(monthlySavings(0n, 100, EPH)).toBe(0n);
  });

  it("parses and formats amounts", () => {
    expect(parseAmount("1.5")).toBe(15n * 10n ** 17n);
    expect(parseAmount("1,000")).toBe(1_000n * EPH);
    expect(parseAmount("-1")).toBeNull();
    expect(parseAmount("abc")).toBeNull();
    expect(formatAmount(1_234_567n * EPH)).toBe("1,234,567");
  });
});

describe("disabled button reasons", () => {
  it("reports wallet and network problems", () => {
    expect(networkReason({ connected: false, chainId: null, simulation: false })).toBe("Wallet not connected");
    expect(networkReason({ connected: true, chainId: 56, simulation: false })).toMatch(/Wrong network/);
    expect(networkReason({ connected: true, chainId: 1, simulation: false })).toBeNull();
    expect(networkReason({ connected: true, chainId: 31337, simulation: false })).toBeNull();
    expect(networkReason(sim)).toBeNull();
  });

  it("reports amount problems for staking", () => {
    expect(stakeReason(sim, { amount: null, balance: 10n })).toBe("Enter an amount");
    expect(stakeReason(sim, { amount: 0n, balance: 10n })).toBe("Amount must be greater than 0");
    expect(stakeReason(sim, { amount: 11n, balance: 10n })).toBe("Insufficient $EPH balance");
    expect(stakeReason(sim, { amount: 5n, balance: 10n, allowance: 0n, needsApproval: true })).toBe("Approval needed");
    expect(stakeReason(sim, { amount: 5n, balance: 10n })).toBeNull();
  });

  it("reports lock and claim reasons", () => {
    expect(unstakeReason(sim, true, 200, 100)).toBe("Lock not expired");
    expect(unstakeReason(sim, false, 0, 100)).toBe("Position already closed");
    expect(unstakeReason(sim, true, 100, 100)).toBeNull();
    expect(claimReason(sim, 0n, 0n)).toBe("Nothing to claim");
    expect(claimReason(sim, 1n, 0n)).toBeNull();
  });

  it("reports bond reasons", () => {
    expect(bondReason(sim, { amount: 1n, balance: 10n }, true)).toBe("Unbond pending: complete it first");
    expect(requestUnbondReason(sim, 0n, false)).toBe("No active bond for this role");
    expect(requestUnbondReason(sim, 5n, true)).toBe("Unbond already pending");
    expect(completeUnbondReason(sim, 0n, 0, 10)).toBe("No unbond requested");
    expect(completeUnbondReason(sim, 5n, 100, 10)).toBe("7 day unbonding period not finished");
    expect(completeUnbondReason(sim, 5n, 10, 10)).toBeNull();
  });
});

describe("forward-only status line", () => {
  it("moves forward only", () => {
    let s: FlowStatus = "Ready";
    s = advanceStatus(s, "Approving");
    expect(s).toBe("Approving");
    s = advanceStatus(s, "Ready");
    expect(s).toBe("Approving");
    s = advanceStatus(s, "Submitting");
    s = advanceStatus(s, "Approving");
    expect(s).toBe("Submitting");
    s = advanceStatus(s, "Confirmed");
    s = advanceStatus(s, "Submitting");
    expect(s).toBe("Confirmed");
  });

  it("allows failure from any active state and resets only to Ready", () => {
    expect(advanceStatus("Submitting", "Failed")).toBe("Failed");
    expect(advanceStatus("Failed", "Confirmed")).toBe("Failed");
    expect(advanceStatus("Failed", "Ready")).toBe("Ready");
  });
});

describe("history persistence", () => {
  it("keeps only confirmed rows and drops corrupt data", () => {
    const rows = appendConfirmed([], { id: "1", action: "Stake", detail: "x", time: 1, mode: "simulation" });
    expect(rows[0].status).toBe("Confirmed");
    const raw = JSON.stringify([...rows, { id: "2", action: "Stake", status: "Submitting" }, { id: "3", action: "Bond", status: "Failed" }]);
    expect(loadHistory(raw)).toHaveLength(1);
    expect(loadHistory("{bad")).toEqual([]);
    expect(loadHistory(null)).toEqual([]);
  });
});

describe("zero supply reduction UI invariants", () => {
  it("splits 40/50/10 with zero reduction", () => {
    const s = splitFees(10_000n);
    expect(s).toEqual({ operator: 4_000n, stakers: 5_000n, insurance: 1_000n, supplyReduction: 0n });
    expect(splitRowsAreZeroReduction()).toBe(true);
    expect(ZERO_REDUCTION_BADGE).toBe("0% Burn / 100% Real Yield & Collateral");
  });

  it("simulation never changes total supply", () => {
    const s = newSimState(1_000);
    const supply = s.totalSupply;
    simApprove(s, "staking");
    simApprove(s, "bonds");
    simStake(s, 20_000n * EPH, 1);
    simBond(s, 1, 5_000n * EPH);
    simRouteFees(s, 10_000n * EPH, 2n * EPH);
    const slashed = simSlash(s, 1);
    expect(slashed).toBe(500n * EPH);
    expect(s.insuranceSlashed).toBe(slashed);
    const earned = simEarned(s);
    expect(earned.eph).toBeGreaterThanOrEqual(5_000n * EPH - 10n);
    expect(earned.eph).toBeLessThanOrEqual(5_000n * EPH);
    expect(earned.eth).toBeGreaterThanOrEqual(1n * EPH - 10n);
    simClaim(s);
    s.now += 91 * 86_400;
    simUnstake(s, 0);
    expect(simStaked(s)).toBe(0n);
    expect(s.totalSupply).toBe(supply);
  });

  it("simulation tier follows staked plus bonded", () => {
    const s = newSimState(1_000);
    simApprove(s, "staking");
    simApprove(s, "bonds");
    simStake(s, 1_000n * EPH, 0);
    simBond(s, 0, 1_000n * EPH);
    expect(simScore(s)).toBe(2_000n * EPH);
    expect(tierForAmount(simScore(s))).toBe(1);
    simRequestUnbond(s, 0);
    expect(simScore(s)).toBe(2_000n * EPH);
  });

  it("round trips simulation state through storage", () => {
    const s = newSimState(1_000);
    simApprove(s, "staking");
    simStake(s, 123n * EPH, 2);
    const back = deserializeSim(serializeSim(s));
    expect(back?.positions[0].amount).toBe(123n * EPH);
    expect(back?.wallet).toBe(s.wallet);
    expect(deserializeSim("nope")).toBeNull();
  });
});
