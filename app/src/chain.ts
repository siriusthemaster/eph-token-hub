// Minimal EIP-1193 access using the injected wallet only. No external RPC hosts are contacted,
// which keeps the single-file bundle inside its strict host allowlist (connect-src 'none').
import { encodeFunctionData, decodeFunctionResult, type Abi } from "viem";

export interface Eip1193 {
  request(args: { method: string; params?: unknown[] }): Promise<unknown>;
  on?(event: string, handler: (...args: unknown[]) => void): void;
}

export function injected(): Eip1193 | null {
  const w = window as unknown as { ethereum?: Eip1193 };
  return w.ethereum ?? null;
}

export const erc20Abi = [
  { type: "function", name: "balanceOf", stateMutability: "view", inputs: [{ type: "address" }], outputs: [{ type: "uint256" }] },
  { type: "function", name: "allowance", stateMutability: "view", inputs: [{ type: "address" }, { type: "address" }], outputs: [{ type: "uint256" }] },
  { type: "function", name: "approve", stateMutability: "nonpayable", inputs: [{ type: "address" }, { type: "uint256" }], outputs: [{ type: "bool" }] },
  { type: "function", name: "totalSupply", stateMutability: "view", inputs: [], outputs: [{ type: "uint256" }] },
] as const satisfies Abi;

export const stakingAbi = [
  { type: "function", name: "stake", stateMutability: "nonpayable", inputs: [{ type: "uint256" }, { type: "uint8" }], outputs: [{ type: "uint256" }] },
  { type: "function", name: "unstake", stateMutability: "nonpayable", inputs: [{ type: "uint256" }], outputs: [{ type: "uint256" }] },
  { type: "function", name: "claimRewards", stateMutability: "nonpayable", inputs: [], outputs: [{ type: "uint256" }, { type: "uint256" }] },
  { type: "function", name: "earned", stateMutability: "view", inputs: [{ type: "address" }], outputs: [{ type: "uint256" }, { type: "uint256" }] },
  { type: "function", name: "totalStakedOf", stateMutability: "view", inputs: [{ type: "address" }], outputs: [{ type: "uint256" }] },
  { type: "function", name: "totalStaked", stateMutability: "view", inputs: [], outputs: [{ type: "uint256" }] },
  { type: "function", name: "positionCount", stateMutability: "view", inputs: [{ type: "address" }], outputs: [{ type: "uint256" }] },
  {
    type: "function",
    name: "positionAt",
    stateMutability: "view",
    inputs: [{ type: "address" }, { type: "uint256" }],
    outputs: [
      { type: "uint256" },
      { type: "uint256" },
      { type: "uint64" },
      { type: "uint64" },
      { type: "uint8" },
      { type: "bool" },
    ],
  },
] as const satisfies Abi;

export const bondsAbi = [
  { type: "function", name: "bond", stateMutability: "nonpayable", inputs: [{ type: "uint8" }, { type: "uint256" }], outputs: [] },
  { type: "function", name: "requestUnbond", stateMutability: "nonpayable", inputs: [{ type: "uint8" }, { type: "uint256" }], outputs: [] },
  { type: "function", name: "completeUnbond", stateMutability: "nonpayable", inputs: [{ type: "uint8" }], outputs: [{ type: "uint256" }] },
  { type: "function", name: "activeBondOf", stateMutability: "view", inputs: [{ type: "address" }, { type: "uint8" }], outputs: [{ type: "uint256" }] },
  { type: "function", name: "unbondingOf", stateMutability: "view", inputs: [{ type: "address" }, { type: "uint8" }], outputs: [{ type: "uint256" }] },
  { type: "function", name: "unbondAvailableAt", stateMutability: "view", inputs: [{ type: "address" }, { type: "uint8" }], outputs: [{ type: "uint64" }] },
  { type: "function", name: "totalBondedOf", stateMutability: "view", inputs: [{ type: "address" }], outputs: [{ type: "uint256" }] },
  { type: "function", name: "totalBonded", stateMutability: "view", inputs: [], outputs: [{ type: "uint256" }] },
  { type: "function", name: "isActiveOperator", stateMutability: "view", inputs: [{ type: "address" }, { type: "uint8" }], outputs: [{ type: "bool" }] },
  { type: "function", name: "minBondOf", stateMutability: "view", inputs: [{ type: "uint8" }], outputs: [{ type: "uint256" }] },
] as const satisfies Abi;

export const insuranceAbi = [
  { type: "function", name: "totalSlashedEPH", stateMutability: "view", inputs: [], outputs: [{ type: "uint256" }] },
  { type: "function", name: "totalFeeReserveEPH", stateMutability: "view", inputs: [], outputs: [{ type: "uint256" }] },
  { type: "function", name: "totalEthReserve", stateMutability: "view", inputs: [], outputs: [{ type: "uint256" }] },
  { type: "function", name: "totalClaimsPaid", stateMutability: "view", inputs: [], outputs: [{ type: "uint256" }] },
  { type: "function", name: "ephBalance", stateMutability: "view", inputs: [], outputs: [{ type: "uint256" }] },
] as const satisfies Abi;

export const routerAbi = [
  { type: "function", name: "operatorBps", stateMutability: "view", inputs: [], outputs: [{ type: "uint16" }] },
  { type: "function", name: "stakerBps", stateMutability: "view", inputs: [], outputs: [{ type: "uint16" }] },
  { type: "function", name: "insuranceBps", stateMutability: "view", inputs: [], outputs: [{ type: "uint16" }] },
  { type: "function", name: "totalEthRouted", stateMutability: "view", inputs: [], outputs: [{ type: "uint256" }] },
  { type: "function", name: "totalEphRouted", stateMutability: "view", inputs: [], outputs: [{ type: "uint256" }] },
] as const satisfies Abi;

export const oracleAbi = [
  { type: "function", name: "holderScore", stateMutability: "view", inputs: [{ type: "address" }], outputs: [{ type: "uint256" }] },
] as const satisfies Abi;

export async function read<T = unknown>(p: Eip1193, to: string, abi: Abi, fn: string, args: unknown[] = []): Promise<T> {
  const data = encodeFunctionData({ abi, functionName: fn, args } as never);
  const res = (await p.request({ method: "eth_call", params: [{ to, data }, "latest"] })) as `0x${string}`;
  return decodeFunctionResult({ abi, functionName: fn, data: res } as never) as T;
}

export async function send(p: Eip1193, from: string, to: string, abi: Abi, fn: string, args: unknown[] = []): Promise<string> {
  const data = encodeFunctionData({ abi, functionName: fn, args } as never);
  const hash = (await p.request({ method: "eth_sendTransaction", params: [{ from, to, data }] })) as string;
  for (let i = 0; i < 120; i++) {
    const r = (await p.request({ method: "eth_getTransactionReceipt", params: [hash] })) as { status?: string } | null;
    if (r) {
      if (r.status === "0x1") return hash;
      throw new Error("transaction reverted");
    }
    await new Promise((res) => setTimeout(res, 1000));
  }
  throw new Error("receipt timeout");
}
