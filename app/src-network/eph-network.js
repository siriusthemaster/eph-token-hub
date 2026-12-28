(function () {
  "use strict";

  const EPH_CA = "0xc1A5D2A623C44408553Fe720570530e1710b9F46";
  const TOTAL_SUPPLY = 1_000_000_000;
  const MAINNET_RPC = "https://ethereum-rpc.publicnode.com";
  const EFFECTIVE_FEE_RATE = 0.0015; // 0.15% modeled average fee capture across stealth sweeps, x402, PIR

  const LOCK_TIERS = [
    { id: 0, name: "Flexible", days: 0, mult: 1.0, label: "Flexible (1.0x)" },
    { id: 1, name: "90 Days", days: 90, mult: 1.5, label: "90 Days (1.5x)" },
    { id: 2, name: "365 Days", days: 365, mult: 2.0, label: "365 Days (2.0x)" },
  ];

  const HOLDER_TIERS = [
    { id: 0, name: "Standard", min: 0, rebatePct: 0, pirDay: 50, lane: "Standard inclusion", sampleMonthlyBaseUsd: 0, sampleDesc: "0% relayer rebate" },
    { id: 1, name: "Builder", min: 2_000, rebatePct: 25, pirDay: 500, lane: "Priority lane", sampleMonthlyBaseUsd: 60, sampleDesc: "Based on $60/mo builder relay + PIR usage" },
    { id: 2, name: "Wallet", min: 10_000, rebatePct: 60, pirDay: 5_000, lane: "High-priority FOCIL/8141", sampleMonthlyBaseUsd: 450, sampleDesc: "Based on $450/mo wallet relay + PIR usage" },
    { id: 3, name: "Swarm", min: 100_000, rebatePct: 100, pirDay: 50_000, lane: "Top FOCIL/8141 priority", sampleMonthlyBaseUsd: 2_400, sampleDesc: "Based on $2,400/mo AI agent swarm relay + PIR usage" },
  ];

  const ROLES = [
    { id: 0, name: "8141/7702 Relayer", minBond: 5_000, detail: "Submits EIP-8141 frames and EIP-7702 delegated sweeps for gasless receive." },
    { id: 1, name: "PIR Node", minBond: 5_000, detail: "Serves Private Information Retrieval stealth scan queries without leaking view keys." },
    { id: 2, name: "ZK Prover / ASP", minBond: 10_000, detail: "Generates association set and innocence proofs for compliant private sweeps." },
    { id: 3, name: "Keystore Sync", minBond: 5_000, detail: "Relays encrypted cross-device keystore updates between user wallets." },
    { id: 4, name: "XMSS Witness", minBond: 5_000, detail: "Publishes stateless post-quantum XMSS signature witnesses." },
  ];

  const state = {
    mode: "mainnet", // "mainnet" | "sandbox"
    activeTab: "stake",
    livePriceUsd: 0.0002373,
    liveEthUsd: 1543,
    liveFdvUsd: 237369,
    priceSource: "Fallback reference ($0.0002373)",

    // Wallet / Mainnet read state
    walletAddress: null,
    walletChainId: null,
    mainnetEphBalance: null,
    lookupAddress: "",
    lookupEphBalance: null,
    lookupStatus: "",

    // Calculator state
    calc: {
      entryPrice: 0.0002373,
      usdInvestment: 237.3,
      ephAmount: 1_000_000,
      targetMult: 10, // null if custom
      targetPrice: 0.002373,
      lockId: 2, // 365d 2.0x default
      dailyVolumeUsd: 2_500_000,
      stakedPct: 25,
    },

    // Interactive Sandbox state (pre-loaded with 250,000 $EPH)
    sim: {
      day: 0,
      walletEph: 250_000,
      stakedEph: 0,
      lockId: 1,
      unlockDay: 0,
      otherWeightedStake: 120_000,
      pendingEth: 0,
      pendingEph: 0,
      claimedEth: 0,
      claimedEph: 0,
      operatorFeesEth: 0,
      operatorFeesEph: 0,
      insuranceEth: 1.25,
      insuranceEph: 15_000,
      totalSlashedEph: 0,
      stakeInput: "100000",
      quoteBaseEth: "0.005",
      roles: ROLES.map(() => ({ bonded: 0, unbonding: 0, unbondReadyDay: 0, active: false, input: "" })),
    },
  };

  function $(id) {
    return document.getElementById(id);
  }

  function fmtNum(n, maxDec) {
    if (!Number.isFinite(n)) return "0";
    const dec = maxDec !== undefined ? maxDec : (Math.abs(n) >= 1000 ? 0 : Math.abs(n) >= 1 ? 2 : 4);
    return n.toLocaleString("en-US", { maximumFractionDigits: dec });
  }

  function fmtUsd(n) {
    if (!Number.isFinite(n)) return "$0";
    const abs = Math.abs(n);
    const sign = n < 0 ? "-" : "";
    if (abs >= 1_000_000_000) return sign + "$" + (abs / 1_000_000_000).toFixed(2) + "B";
    if (abs >= 1_000_000) return sign + "$" + (abs / 1_000_000).toFixed(2) + "M";
    if (abs >= 10_000) return sign + "$" + abs.toLocaleString("en-US", { maximumFractionDigits: 0 });
    if (abs >= 1) return sign + "$" + abs.toLocaleString("en-US", { minimumFractionDigits: 2, maximumFractionDigits: 2 });
    return sign + "$" + abs.toFixed(6);
  }

  function fmtPrice(p) {
    if (!Number.isFinite(p) || p <= 0) return "$0.00";
    if (p >= 1) return "$" + p.toFixed(2);
    if (p >= 0.01) return "$" + p.toFixed(4);
    return "$" + p.toFixed(7).replace(/0+$/, "").replace(/.$/, "");
  }

  function shortAddr(addr) {
    if (!addr || addr.length < 10) return addr || "";
    return addr.slice(0, 6) + "..." + addr.slice(-4);
  }

  function tierForEph(amount) {
    for (let i = HOLDER_TIERS.length - 1; i >= 0; i--) {
      if (amount >= HOLDER_TIERS[i].min) return HOLDER_TIERS[i];
    }
    return HOLDER_TIERS[0];
  }

  function setStatus(text, isWarn) {
    const el = $("status-text");
    const dot = $("status-dot");
    if (el) el.textContent = text;
    if (dot) dot.className = "status-dot" + (isWarn ? " warn" : "");
  }

  // ---- Live Mainnet Price & Balance Readers ----
  async function loadLiveStats() {
    try {
      const r = await fetch("/eph-stats.json", { cache: "no-store" });
      if (!r.ok) return;
      const d = await r.json();
      if (d && typeof d.priceUsd === "number" && d.priceUsd > 0) {
        state.livePriceUsd = d.priceUsd;
        state.liveFdvUsd = d.fdvUsd || d.priceUsd * TOTAL_SUPPLY;
        if (typeof d.priceEth === "number" && d.priceEth > 0) {
          state.liveEthUsd = d.priceUsd / d.priceEth;
        }
        state.priceSource = "Live via /eph-stats.json";
        // Sync calculator entry price on initial load
        state.calc.entryPrice = d.priceUsd;
        state.calc.usdInvestment = Number((state.calc.ephAmount * d.priceUsd).toFixed(2));
        if (state.calc.targetMult) {
          state.calc.targetPrice = d.priceUsd * state.calc.targetMult;
        }
        syncCalcInputs();
        renderAll();
      }
    } catch (_) {
      // Offline / standalone bundle keeps fallback price cleanly
    }
  }

  function encodeBalanceOf(address) {
    const clean = address.toLowerCase().replace(/^0x/, "");
    return "0x70a08231" + clean.padStart(64, "0");
  }

  function hexToEphNumber(hex) {
    if (!hex || hex === "0x") return 0;
    const raw = BigInt(hex);
    const whole = raw / 1000000000000000000n;
    const frac = (raw % 1000000000000000000n) / 100000000000000n; // 4 decimals
    return Number(whole) + Number(frac) / 10000;
  }

  async function readMainnetEphBalance(address, preferWallet) {
    const data = encodeBalanceOf(address);
    if (preferWallet && window.ethereum && state.walletChainId === 1) {
      try {
        const hex = await window.ethereum.request({
          method: "eth_call",
          params: [{ to: EPH_CA, data }, "latest"],
        });
        return hexToEphNumber(hex);
      } catch (_) {
        // Fallback to publicnode below
      }
    }
    const resp = await fetch(MAINNET_RPC, {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({
        jsonrpc: "2.0",
        id: 1,
        method: "eth_call",
        params: [{ to: EPH_CA, data }, "latest"],
      }),
    });
    if (!resp.ok) throw new Error("RPC HTTP " + resp.status);
    const json = await resp.json();
    if (json.error) throw new Error(json.error.message || "RPC error");
    return hexToEphNumber(json.result);
  }

  async function connectWallet() {
    if (!window.ethereum) {
      setStatus("No EIP-1193 wallet detected in browser. Use Read-Only Address Lookup or Interactive Sandbox.", true);
      return;
    }
    try {
      setStatus("Connecting wallet for read-only Ethereum Mainnet $EPH balance check...", false);
      const accounts = await window.ethereum.request({ method: "eth_requestAccounts" });
      const chainHex = await window.ethereum.request({ method: "eth_chainId" });
      const addr = accounts && accounts[0];
      if (!addr) {
        setStatus("Wallet connection cancelled by user.", true);
        return;
      }
      state.walletAddress = addr;
      state.walletChainId = parseInt(chainHex, 16);
      const bal = await readMainnetEphBalance(addr, true);
      state.mainnetEphBalance = bal;
      const tier = tierForEph(bal);
      const netNote = state.walletChainId === 1
        ? "Ethereum Mainnet"
        : "Wallet on chain " + state.walletChainId + " (read balance via Mainnet RPC)";
      setStatus(
        "Connected " + shortAddr(addr) + " (" + netNote + "). Live $EPH balance: " + fmtNum(bal, 2) + " $EPH (" + tier.name + " tier eligible).",
        state.walletChainId !== 1
      );
      renderAll();
    } catch (err) {
      setStatus("Wallet check failed: " + (err && err.message ? err.message : String(err)), true);
    }
  }

  async function runAddressLookup() {
    const input = $("lookup-addr");
    const raw = (input ? input.value : "").trim();
    if (!/^0x[0-9a-fA-F]{40}$/.test(raw)) {
      state.lookupStatus = "Enter a valid 42-character Ethereum 0x address.";
      setStatus("Address lookup requires a valid 0x Ethereum address.", true);
      renderWalletCard();
      return;
    }
    state.lookupAddress = raw;
    state.lookupStatus = "Reading live Ethereum Mainnet $EPH balance...";
    renderWalletCard();
    try {
      const bal = await readMainnetEphBalance(raw, false);
      state.lookupEphBalance = bal;
      const tier = tierForEph(bal);
      state.lookupStatus = "Verified via Mainnet eth_call: " + fmtNum(bal, 2) + " $EPH (" + tier.name + " tier)";
      setStatus("Read-only lookup " + shortAddr(raw) + ": " + fmtNum(bal, 2) + " $EPH (" + tier.name + " tier, " + tier.rebatePct + "% relayer rebate).", false);
      renderAll();
    } catch (err) {
      state.lookupStatus = "RPC lookup failed: " + (err && err.message ? err.message : String(err));
      setStatus(state.lookupStatus, true);
      renderWalletCard();
    }
  }

  // ---- Calculator ----
  function syncCalcInputs() {
    const c = state.calc;
    const setVal = (id, v) => {
      const el = $(id);
      if (el && document.activeElement !== el) el.value = String(v);
    };
    setVal("calc-usd", Number(c.usdInvestment.toFixed(2)));
    setVal("calc-eph", Math.round(c.ephAmount));
    setVal("calc-usd-range", Math.min(250_000, Math.max(10, Math.round(c.usdInvestment))));
    setVal("calc-entry-price", c.entryPrice);
    setVal("calc-target-price", Number(c.targetPrice.toPrecision(6)));
    setVal("calc-vol-range", c.dailyVolumeUsd);
    setVal("calc-staked-range", c.stakedPct);
  }

  function renderCalculator() {
    const c = state.calc;
    const lock = LOCK_TIERS[c.lockId];
    const eph = Math.max(0, c.ephAmount);
    const entry = Math.max(1e-9, c.entryPrice);
    const target = Math.max(1e-9, c.targetPrice);
    const usdIn = Math.max(0, c.usdInvestment);

    const projectedUsd = eph * target;
    const pnlUsd = projectedUsd - usdIn;
    const mult = target / entry;
    const targetFdv = target * TOTAL_SUPPLY;

    const annualFeesUsd = c.dailyVolumeUsd * 365 * EFFECTIVE_FEE_RATE;
    const stakerPoolUsd = annualFeesUsd * 0.50;
    const stakedSupplyEph = TOTAL_SUPPLY * (c.stakedPct / 100);
    const userWeighted = eph * lock.mult;
    const totalWeighted = stakedSupplyEph * 1.35 + userWeighted;
    const share = totalWeighted > 0 ? userWeighted / totalWeighted : 0;
    const annualYieldUsd = stakerPoolUsd * share;
    const annualYieldEth = state.liveEthUsd > 0 ? annualYieldUsd / state.liveEthUsd : 0;
    const annualYieldEph = target > 0 ? annualYieldUsd / target : 0;
    const modeledApy = usdIn > 0 ? (annualYieldUsd / usdIn) * 100 : 0;

    const tier = tierForEph(eph);
    const nextTier = HOLDER_TIERS[tier.id + 1] || null;
    const progressPct = nextTier
      ? Math.min(100, Math.max(0, ((eph - tier.min) / (nextTier.min - tier.min)) * 100))
      : 100;
    const monthlySavingsUsd = (tier.sampleMonthlyBaseUsd * tier.rebatePct) / 100;

    $("out-proj-usd").textContent = fmtUsd(projectedUsd);
    $("out-pnl").textContent =
      (pnlUsd >= 0 ? "+" : "") + fmtUsd(pnlUsd) + " (" + mult.toFixed(mult >= 10 ? 1 : 2) + "x scenario)";
    $("out-pnl").style.color = pnlUsd >= 0 ? "var(--emerald)" : "var(--red)";
    $("out-fdv-badge").textContent = "Scenario FDV: " + fmtUsd(targetFdv);

    $("out-yield-usd").textContent = fmtUsd(annualYieldUsd) + " / yr";
    $("out-yield-sub").textContent =
      fmtNum(annualYieldEth, 3) + " ETH + " + fmtNum(annualYieldEph, 0) + " $EPH eq.";
    $("out-apy").textContent = modeledApy >= 1000 ? ">999%" : modeledApy.toFixed(1) + "%";
    $("out-apy-sub").textContent = "50% staker pool (" + fmtUsd(stakerPoolUsd) + "/yr)";

    $("out-tier-name").textContent = tier.name + " Tier";
    $("out-tier-pill").textContent = tier.rebatePct === 100 ? "0-FEE RELAYER" : tier.rebatePct + "% REBATE";
    $("out-tier-prog").style.width = progressPct.toFixed(1) + "%";
    $("out-tier-next").textContent = nextTier
      ? fmtNum(Math.max(0, nextTier.min - eph), 0) + " $EPH to " + nextTier.name + " (" + fmtNum(nextTier.min, 0) + " $EPH)"
      : "Maximum Swarm tier unlocked (0-fee relayer + 50,000 PIR/day)";

    $("out-rebate").textContent = tier.rebatePct === 100 ? "100% (0-Fee)" : tier.rebatePct + "%";
    $("out-pir").textContent = fmtNum(tier.pirDay, 0) + " / day";
    $("out-savings").textContent = fmtUsd(monthlySavingsUsd) + " / mo";
    $("out-lane").textContent = tier.lane + " (" + tier.sampleDesc + ")";

    $("calc-vol-label").textContent = fmtUsd(c.dailyVolumeUsd) + " / day";
    $("calc-staked-label").textContent = c.stakedPct + "% (" + fmtNum((TOTAL_SUPPLY * c.stakedPct) / 100, 0) + " $EPH)";
    $("calc-target-fdv-hint").textContent = "FDV: " + fmtUsd(targetFdv);

    document.querySelectorAll("[data-mult]").forEach((btn) => {
      const m = Number(btn.getAttribute("data-mult"));
      btn.classList.toggle("active", c.targetMult === m);
    });
    document.querySelectorAll("[data-calc-lock]").forEach((btn) => {
      const id = Number(btn.getAttribute("data-calc-lock"));
      btn.classList.toggle("active", c.lockId === id);
    });
  }

  // ---- KPI & Wallet Card ----
  function renderKpis() {
    $("kpi-price").textContent = fmtPrice(state.livePriceUsd);
    $("kpi-fdv").textContent = "FDV " + fmtUsd(state.liveFdvUsd) + " (" + state.priceSource + ")";
  }

  function activeUserEphScore() {
    if (state.mode === "sandbox") {
      return state.sim.walletEph + state.sim.stakedEph;
    }
    if (state.mainnetEphBalance !== null) return state.mainnetEphBalance;
    if (state.lookupEphBalance !== null) return state.lookupEphBalance;
    return 0;
  }

  function renderWalletCard() {
    const modeTitle = $("wallet-mode-title");
    const modeDesc = $("wallet-mode-desc");
    const balEl = $("wm-bal");
    const tierEl = $("wm-tier");
    const rebateEl = $("wm-rebate");
    const pirEl = $("wm-pir");
    const lookupNote = $("lookup-status");

    if (state.mode === "sandbox") {
      const total = state.sim.walletEph + state.sim.stakedEph;
      const tier = tierForEph(total);
      modeTitle.textContent = "Interactive Sandbox Active (Day " + state.sim.day + ")";
      modeDesc.textContent = "Pre-loaded with 250,000 simulated $EPH. Test staking, 40/50/10 fee routing, 5-role operator bonds, slashing-to-insurance, and time locks with zero gas.";
      balEl.textContent = fmtNum(state.sim.walletEph, 0) + " liquid / " + fmtNum(state.sim.stakedEph, 0) + " staked";
      tierEl.textContent = tier.name;
      rebateEl.textContent = tier.rebatePct === 100 ? "100% (0-Fee)" : tier.rebatePct + "%";
      pirEl.textContent = fmtNum(tier.pirDay, 0) + "/day";
    } else {
      const hasWallet = state.walletAddress !== null;
      const hasLookup = state.lookupEphBalance !== null;
      const bal = hasWallet ? (state.mainnetEphBalance || 0) : hasLookup ? state.lookupEphBalance : 0;
      const tier = tierForEph(bal);
      modeTitle.textContent = hasWallet
        ? "Live Ethereum Mainnet Check: " + shortAddr(state.walletAddress)
        : hasLookup
          ? "Read-Only Mainnet Check: " + shortAddr(state.lookupAddress)
          : "Live Ethereum Mainnet $EPH Check (Pre-Mainnet Staking Preview)";
      modeDesc.textContent = "Connect your wallet or paste any Ethereum address to verify real mainnet $EPH balance and Holder Tier eligibility right now (zero gas). Staking and bond contracts are locally verified (Foundry 34/34, Slither clean) in pre-mainnet preview; switch to Sandbox to execute full flows.";
      balEl.textContent = (hasWallet || hasLookup) ? fmtNum(bal, 2) + " $EPH (" + fmtUsd(bal * state.livePriceUsd) + ")" : "Not checked yet";
      tierEl.textContent = (hasWallet || hasLookup) ? tier.name : "Connect or lookup";
      rebateEl.textContent = (hasWallet || hasLookup) ? (tier.rebatePct === 100 ? "100% (0-Fee)" : tier.rebatePct + "%") : "-";
      pirEl.textContent = (hasWallet || hasLookup) ? fmtNum(tier.pirDay, 0) + "/day" : "-";
    }
    if (lookupNote) lookupNote.textContent = state.lookupStatus || "Reads ERC-20 balanceOf on Ethereum Mainnet (0xc1A5...9F46).";

    // Update top buttons
    const cBtn = $("btn-connect");
    if (cBtn) {
      cBtn.textContent = state.walletAddress ? shortAddr(state.walletAddress) : "Connect Wallet";
    }
    $("mode-mainnet").classList.toggle("active", state.mode === "mainnet");
    $("mode-sandbox").classList.toggle("active", state.mode === "sandbox");
  }

  // ---- Workspace: Stake & Yield ----
  function setActionBtn(btnId, reasonId, disabledReason) {
    const btn = $(btnId);
    const rEl = $(reasonId);
    if (!btn) return;
    if (disabledReason) {
      btn.disabled = true;
      btn.setAttribute("data-reason", disabledReason);
      if (rEl) {
        rEl.textContent = "Disabled: " + disabledReason;
        rEl.style.display = "block";
      }
    } else {
      btn.disabled = false;
      btn.removeAttribute("data-reason");
      if (rEl) {
        rEl.textContent = "";
        rEl.style.display = "none";
      }
    }
  }

  function renderStakeTab() {
    const s = state.sim;
    const isSandbox = state.mode === "sandbox";
    const lock = LOCK_TIERS[s.lockId];
    const amt = Number(s.stakeInput) || 0;

    $("sim-day").textContent = "Day " + s.day;
    $("sim-wallet-eph").textContent = fmtNum(s.walletEph, 2) + " $EPH";
    $("sim-staked-eph").textContent = fmtNum(s.stakedEph, 2) + " $EPH";
    $("sim-lock-info").textContent = s.stakedEph > 0
      ? lock.label + (s.unlockDay > s.day ? " (unlocks Day " + s.unlockDay + ")" : " (unlocked)")
      : "No active stake";
    $("sim-pending").textContent = fmtNum(s.pendingEth, 4) + " ETH + " + fmtNum(s.pendingEph, 1) + " $EPH";
    $("sim-claimed").textContent = fmtNum(s.claimedEth, 4) + " ETH + " + fmtNum(s.claimedEph, 1) + " $EPH";
    $("sim-op-fees").textContent = fmtNum(s.operatorFeesEth, 4) + " ETH + " + fmtNum(s.operatorFeesEph, 1) + " $EPH";

    document.querySelectorAll("[data-sim-lock]").forEach((btn) => {
      btn.classList.toggle("active", Number(btn.getAttribute("data-sim-lock")) === s.lockId);
    });

    // Strict disabled-button reasons
    let stakeReason = null;
    if (!isSandbox) stakeReason = "Contracts are in pre-mainnet preview. Switch to Sandbox mode to test staking.";
    else if (amt <= 0) stakeReason = "Enter a $EPH stake amount greater than 0.";
    else if (amt > s.walletEph) stakeReason = "Insufficient sandbox balance (" + fmtNum(s.walletEph, 0) + " $EPH available).";
    setActionBtn("btn-stake", "reason-stake", stakeReason);

    let unstakeReason = null;
    if (!isSandbox) unstakeReason = "Contracts are in pre-mainnet preview. Switch to Sandbox mode to test unstaking.";
    else if (s.stakedEph <= 0) unstakeReason = "No staked $EPH balance to withdraw.";
    else if (s.day < s.unlockDay) unstakeReason = "Stake is time-locked until Day " + s.unlockDay + " (" + (s.unlockDay - s.day) + " days remaining). Use Advance +7 Days to test unlock.";
    setActionBtn("btn-unstake", "reason-unstake", unstakeReason);

    let claimReason = null;
    if (!isSandbox) claimReason = "Contracts are in pre-mainnet preview. Switch to Sandbox mode to test reward claims.";
    else if (s.pendingEth <= 0 && s.pendingEph <= 0) claimReason = "No accrued rewards yet. Stake $EPH and click Simulate Fee Inflow.";
    setActionBtn("btn-claim", "reason-claim", claimReason);

    const simOnlyReason = isSandbox ? null : "Switch to Sandbox mode to simulate network fee inflow or time advancement.";
    setActionBtn("btn-sim-fees", "reason-sim-fees", simOnlyReason);
    setActionBtn("btn-adv-1", "reason-adv-1", simOnlyReason);
    setActionBtn("btn-adv-7", "reason-adv-7", simOnlyReason);
  }

  function renderRolesTab() {
    const container = $("roles-grid");
    if (!container) return;
    const isSandbox = state.mode === "sandbox";
    const s = state.sim;
    container.innerHTML = ROLES.map((role, idx) => {
      const r = s.roles[idx];
      const statusPill = r.active
        ? '<span class="pill emerald">Active Bond</span>'
        : r.unbonding > 0
          ? '<span class="pill amber">Unbonding (Day ' + r.unbondReadyDay + ')</span>'
          : '<span class="pill subtle">Inactive</span>';

      const bondReason = !isSandbox
        ? "Pre-mainnet preview: switch to Sandbox to bond."
        : s.walletEph < role.minBond
          ? "Need at least " + fmtNum(role.minBond, 0) + " $EPH in sandbox wallet."
          : "";
      const reqUnbondReason = !isSandbox
        ? "Pre-mainnet preview: switch to Sandbox."
        : r.bonded <= 0
          ? "No active bonded $EPH in this role."
          : "";
      const compUnbondReason = !isSandbox
        ? "Pre-mainnet preview: switch to Sandbox."
        : r.unbonding <= 0
          ? "No pending unbond request."
          : s.day < r.unbondReadyDay
            ? "7-day unbonding cooldown ends on Day " + r.unbondReadyDay + "."
            : "";
      const slashReason = !isSandbox
        ? "Pre-mainnet preview: switch to Sandbox."
        : (r.bonded + r.unbonding) <= 0
          ? "No bonded or unbonding $EPH to slash."
          : "";

      return (
        '<div class="role-card">' +
          '<div class="role-head"><h4>' + role.name + '</h4>' + statusPill + '</div>' +
          '<p style="font-size:13px;color:var(--t2)">' + role.detail + '</p>' +
          '<div class="role-stats num">' +
            '<div><div class="wm-k">Min Bond</div><div class="mono" style="font-weight:700">' + fmtNum(role.minBond, 0) + ' $EPH</div></div>' +
            '<div><div class="wm-k">Your Bonded</div><div class="mono" style="font-weight:700">' + fmtNum(r.bonded, 0) + ' $EPH</div></div>' +
            '<div><div class="wm-k">Unbonding</div><div class="mono">' + fmtNum(r.unbonding, 0) + ' $EPH</div></div>' +
            '<div><div class="wm-k">Slash Sink</div><div class="mono" style="color:var(--emerald)">100% Insurance</div></div>' +
          '</div>' +
          '<div class="role-actions">' +
            '<div class="btn-wrap">' +
              '<button class="btn sm primary" data-role-bond="' + idx + '"' + (bondReason ? " disabled" : "") + '>Bond ' + fmtNum(role.minBond, 0) + ' $EPH</button>' +
              (bondReason ? '<div class="btn-reason">Disabled: ' + bondReason + '</div>' : "") +
            '</div>' +
            '<div class="btn-wrap">' +
              '<button class="btn sm" data-role-req-unbond="' + idx + '"' + (reqUnbondReason ? " disabled" : "") + '>Request Unbond (7d)</button>' +
              (reqUnbondReason ? '<div class="btn-reason">Disabled: ' + reqUnbondReason + '</div>' : "") +
            '</div>' +
            '<div class="btn-wrap">' +
              '<button class="btn sm" data-role-comp-unbond="' + idx + '"' + (compUnbondReason ? " disabled" : "") + '>Complete Unbond</button>' +
              (compUnbondReason ? '<div class="btn-reason">Disabled: ' + compUnbondReason + '</div>' : "") +
            '</div>' +
            '<div class="btn-wrap">' +
              '<button class="btn sm danger" data-role-slash="' + idx + '"' + (slashReason ? " disabled" : "") + '>Simulate 25% Slash</button>' +
              (slashReason ? '<div class="btn-reason">Disabled: ' + slashReason + '</div>' : "") +
            '</div>' +
          '</div>' +
        '</div>'
      );
    }).join("");
  }

  function renderQuotasTab() {
    const score = activeUserEphScore();
    const activeTier = tierForEph(score);
    const tbody = $("quotas-tbody");
    if (tbody) {
      tbody.innerHTML = HOLDER_TIERS.map((t) => {
        const isCurrent = t.id === activeTier.id;
        return (
          '<tr class="' + (isCurrent ? "active-row" : "") + '">' +
            '<td><strong>' + t.name + '</strong>' + (isCurrent ? ' <span class="pill" style="margin-left:6px">Active</span>' : "") + '</td>' +
            '<td class="mono num">' + fmtNum(t.min, 0) + ' $EPH</td>' +
            '<td class="mono num">' + (t.rebatePct === 100 ? "100% (0-Fee)" : t.rebatePct + "%") + '</td>' +
            '<td class="mono num">' + fmtNum(t.pirDay, 0) + ' / day</td>' +
            '<td>' + t.lane + '</td>' +
          '</tr>'
        );
      }).join("");
    }
    const baseFee = Math.max(0, Number(state.sim.quoteBaseEth) || 0);
    const netFee = baseFee * (1 - activeTier.rebatePct / 100);
    $("quote-result").textContent =
      "Tier " + activeTier.name + " (" + fmtNum(score, 0) + " $EPH): Net relayer fee " +
      netFee.toFixed(5) + " ETH (rebate " + activeTier.rebatePct + "%, saved " + (baseFee - netFee).toFixed(5) + " ETH per sweep).";
  }

  function renderInsuranceTab() {
    const s = state.sim;
    $("ins-eth").textContent = fmtNum(s.insuranceEth, 4) + " ETH";
    $("ins-eph").textContent = fmtNum(s.insuranceEph, 1) + " $EPH";
    $("ins-slashed").textContent = fmtNum(s.totalSlashedEph, 1) + " $EPH";
    $("ins-cap").textContent = fmtNum(s.insuranceEph * 0.1, 1) + " $EPH / " + fmtNum(s.insuranceEth * 0.1, 4) + " ETH";
  }

  function renderTabs() {
    document.querySelectorAll("[data-tab]").forEach((btn) => {
      btn.classList.toggle("active", btn.getAttribute("data-tab") === state.activeTab);
    });
    document.querySelectorAll("[data-panel]").forEach((p) => {
      p.classList.toggle("active", p.getAttribute("data-panel") === state.activeTab);
    });
  }

  function renderAll() {
    renderKpis();
    renderCalculator();
    renderWalletCard();
    renderTabs();
    renderStakeTab();
    renderRolesTab();
    renderQuotasTab();
    renderInsuranceTab();
  }

  // ---- Event Wiring ----
  function bindEvents() {
    $("mode-mainnet").addEventListener("click", () => {
      state.mode = "mainnet";
      setStatus("Switched to Live Ethereum Mainnet read mode (zero gas balance & tier verification).", false);
      renderAll();
    });
    $("mode-sandbox").addEventListener("click", () => {
      state.mode = "sandbox";
      setStatus("Switched to Interactive Sandbox (250,000 simulated $EPH ready for staking, fee routing, and bonds).", false);
      renderAll();
    });
    $("btn-connect").addEventListener("click", connectWallet);
    $("btn-lookup").addEventListener("click", runAddressLookup);

    // Calculator inputs
    $("calc-usd").addEventListener("input", (e) => {
      const v = Math.max(0, Number(e.target.value) || 0);
      state.calc.usdInvestment = v;
      state.calc.ephAmount = state.calc.entryPrice > 0 ? v / state.calc.entryPrice : 0;
      syncCalcInputs();
      renderCalculator();
    });
    $("calc-usd-range").addEventListener("input", (e) => {
      const v = Math.max(0, Number(e.target.value) || 0);
      state.calc.usdInvestment = v;
      state.calc.ephAmount = state.calc.entryPrice > 0 ? v / state.calc.entryPrice : 0;
      syncCalcInputs();
      renderCalculator();
    });
    $("calc-eph").addEventListener("input", (e) => {
      const v = Math.max(0, Number(e.target.value) || 0);
      state.calc.ephAmount = v;
      state.calc.usdInvestment = v * state.calc.entryPrice;
      syncCalcInputs();
      renderCalculator();
    });
    $("calc-entry-price").addEventListener("input", (e) => {
      const p = Math.max(1e-9, Number(e.target.value) || 1e-9);
      state.calc.entryPrice = p;
      state.calc.usdInvestment = state.calc.ephAmount * p;
      if (state.calc.targetMult) state.calc.targetPrice = p * state.calc.targetMult;
      syncCalcInputs();
      renderCalculator();
    });
    $("calc-target-price").addEventListener("input", (e) => {
      const p = Math.max(1e-9, Number(e.target.value) || 1e-9);
      state.calc.targetMult = null;
      state.calc.targetPrice = p;
      renderCalculator();
    });
    $("calc-vol-range").addEventListener("input", (e) => {
      state.calc.dailyVolumeUsd = Number(e.target.value) || 50_000;
      renderCalculator();
    });
    $("calc-staked-range").addEventListener("input", (e) => {
      state.calc.stakedPct = Number(e.target.value) || 25;
      renderCalculator();
    });

    document.querySelectorAll("[data-preset-eph]").forEach((btn) => {
      btn.addEventListener("click", () => {
        const amt = Number(btn.getAttribute("data-preset-eph"));
        state.calc.ephAmount = amt;
        state.calc.usdInvestment = amt * state.calc.entryPrice;
        syncCalcInputs();
        renderCalculator();
      });
    });
    document.querySelectorAll("[data-preset-usd]").forEach((btn) => {
      btn.addEventListener("click", () => {
        const usd = Number(btn.getAttribute("data-preset-usd"));
        state.calc.usdInvestment = usd;
        state.calc.ephAmount = state.calc.entryPrice > 0 ? usd / state.calc.entryPrice : 0;
        syncCalcInputs();
        renderCalculator();
      });
    });
    document.querySelectorAll("[data-mult]").forEach((btn) => {
      btn.addEventListener("click", () => {
        const m = Number(btn.getAttribute("data-mult"));
        state.calc.targetMult = m;
        state.calc.targetPrice = state.calc.entryPrice * m;
        syncCalcInputs();
        renderCalculator();
      });
    });
    document.querySelectorAll("[data-calc-lock]").forEach((btn) => {
      btn.addEventListener("click", () => {
        state.calc.lockId = Number(btn.getAttribute("data-calc-lock"));
        renderCalculator();
      });
    });
    $("btn-load-sandbox").addEventListener("click", () => {
      state.mode = "sandbox";
      state.activeTab = "stake";
      const capped = Math.min(state.sim.walletEph, Math.max(1_000, Math.round(state.calc.ephAmount)));
      state.sim.stakeInput = String(capped);
      state.sim.lockId = state.calc.lockId;
      $("sim-stake-input").value = state.sim.stakeInput;
      setStatus("Loaded " + fmtNum(capped, 0) + " $EPH (" + LOCK_TIERS[state.sim.lockId].label + ") into Interactive Sandbox.", false);
      renderAll();
      const ws = $("workspace");
      if (ws) ws.scrollIntoView({ behavior: "smooth" });
    });

    // Tabs
    document.querySelectorAll("[data-tab]").forEach((btn) => {
      btn.addEventListener("click", () => {
        state.activeTab = btn.getAttribute("data-tab");
        renderTabs();
      });
    });

    // Sandbox Stake & Fee Routing
    $("sim-stake-input").addEventListener("input", (e) => {
      state.sim.stakeInput = e.target.value;
      renderStakeTab();
    });
    document.querySelectorAll("[data-sim-lock]").forEach((btn) => {
      btn.addEventListener("click", () => {
        state.sim.lockId = Number(btn.getAttribute("data-sim-lock"));
        renderStakeTab();
      });
    });
    $("btn-stake").addEventListener("click", () => {
      const amt = Number(state.sim.stakeInput) || 0;
      if (state.mode !== "sandbox" || amt <= 0 || amt > state.sim.walletEph) return;
      const lock = LOCK_TIERS[state.sim.lockId];
      state.sim.walletEph -= amt;
      state.sim.stakedEph += amt;
      state.sim.unlockDay = Math.max(state.sim.unlockDay, state.sim.day + lock.days);
      setStatus("Sandbox: Staked " + fmtNum(amt, 0) + " $EPH with " + lock.label + " (unlocks Day " + state.sim.unlockDay + ").", false);
      renderAll();
    });
    $("btn-unstake").addEventListener("click", () => {
      if (state.mode !== "sandbox" || state.sim.stakedEph <= 0 || state.sim.day < state.sim.unlockDay) return;
      const returned = state.sim.stakedEph;
      state.sim.stakedEph = 0;
      state.sim.walletEph += returned;
      state.sim.unlockDay = 0;
      setStatus("Sandbox: Unstaked " + fmtNum(returned, 0) + " $EPH back to wallet (0% burn, 100% conserved).", false);
      renderAll();
    });
    $("btn-claim").addEventListener("click", () => {
      if (state.mode !== "sandbox" || (state.sim.pendingEth <= 0 && state.sim.pendingEph <= 0)) return;
      const eth = state.sim.pendingEth;
      const eph = state.sim.pendingEph;
      state.sim.pendingEth = 0;
      state.sim.pendingEph = 0;
      state.sim.claimedEth += eth;
      state.sim.claimedEph += eph;
      state.sim.walletEph += eph;
      setStatus("Sandbox: Claimed " + fmtNum(eth, 4) + " ETH and " + fmtNum(eph, 1) + " $EPH real fee-yield.", false);
      renderAll();
    });
    $("btn-sim-fees").addEventListener("click", () => {
      if (state.mode !== "sandbox") return;
      const inflowEth = 0.5;
      const inflowEph = 10_000;
      // 40% operators, 50% stakers, 10% insurance, 0% burn
      state.sim.operatorFeesEth += inflowEth * 0.4;
      state.sim.operatorFeesEph += inflowEph * 0.4;
      state.sim.insuranceEth += inflowEth * 0.1;
      state.sim.insuranceEph += inflowEph * 0.1;

      const userWeighted = state.sim.stakedEph * LOCK_TIERS[state.sim.lockId].mult;
      const totalWeighted = state.sim.otherWeightedStake + userWeighted;
      const share = totalWeighted > 0 ? userWeighted / totalWeighted : 0;
      state.sim.pendingEth += inflowEth * 0.5 * share;
      state.sim.pendingEph += inflowEph * 0.5 * share;
      setStatus("Sandbox: Routed 0.5 ETH + 10,000 $EPH (40% operators / 50% stakers / 10% insurance, 0% burn).", false);
      renderAll();
    });
    $("btn-adv-1").addEventListener("click", () => {
      if (state.mode !== "sandbox") return;
      state.sim.day += 1;
      setStatus("Sandbox: Advanced clock to Day " + state.sim.day + ".", false);
      renderAll();
    });
    $("btn-adv-7").addEventListener("click", () => {
      if (state.mode !== "sandbox") return;
      state.sim.day += 7;
      setStatus("Sandbox: Advanced clock by 7 days to Day " + state.sim.day + ".", false);
      renderAll();
    });

    // Delegated role actions
    $("roles-grid").addEventListener("click", (e) => {
      const target = e.target.closest("button");
      if (!target || target.disabled || state.mode !== "sandbox") return;
      const bIdx = target.getAttribute("data-role-bond");
      const reqIdx = target.getAttribute("data-role-req-unbond");
      const compIdx = target.getAttribute("data-role-comp-unbond");
      const slashIdx = target.getAttribute("data-role-slash");

      if (bIdx !== null) {
        const i = Number(bIdx);
        const role = ROLES[i];
        if (state.sim.walletEph < role.minBond) return;
        state.sim.walletEph -= role.minBond;
        state.sim.roles[i].bonded += role.minBond;
        state.sim.roles[i].active = true;
        setStatus("Sandbox: Bonded " + fmtNum(role.minBond, 0) + " $EPH to " + role.name + ".", false);
        renderAll();
      } else if (reqIdx !== null) {
        const i = Number(reqIdx);
        const r = state.sim.roles[i];
        if (r.bonded <= 0) return;
        r.unbonding += r.bonded;
        r.bonded = 0;
        r.active = false;
        r.unbondReadyDay = state.sim.day + 7;
        setStatus("Sandbox: Requested 7-day unbond for " + ROLES[i].name + " (ready Day " + r.unbondReadyDay + ", still slashable during cooldown).", false);
        renderAll();
      } else if (compIdx !== null) {
        const i = Number(compIdx);
        const r = state.sim.roles[i];
        if (r.unbonding <= 0 || state.sim.day < r.unbondReadyDay) return;
        state.sim.walletEph += r.unbonding;
        const amt = r.unbonding;
        r.unbonding = 0;
        r.unbondReadyDay = 0;
        setStatus("Sandbox: Completed unbond of " + fmtNum(amt, 0) + " $EPH from " + ROLES[i].name + ".", false);
        renderAll();
      } else if (slashIdx !== null) {
        const i = Number(slashIdx);
        const r = state.sim.roles[i];
        const total = r.bonded + r.unbonding;
        if (total <= 0) return;
        const slashAmt = Math.round(total * 0.25);
        const fromBonded = Math.min(r.bonded, slashAmt);
        r.bonded -= fromBonded;
        r.unbonding -= (slashAmt - fromBonded);
        if (r.bonded < ROLES[i].minBond) r.active = false;
        state.sim.insuranceEph += slashAmt;
        state.sim.totalSlashedEph += slashAmt;
        setStatus("Sandbox: Slashed " + fmtNum(slashAmt, 0) + " $EPH from " + ROLES[i].name + " -> 100% sent to Insurance Reserve (0% burned).", true);
        renderAll();
      }
    });

    // Quota fee simulator
    $("quote-base-eth").addEventListener("input", (e) => {
      state.sim.quoteBaseEth = e.target.value;
      renderQuotasTab();
    });
  }

  document.addEventListener("DOMContentLoaded", () => {
    bindEvents();
    syncCalcInputs();
    renderAll();
    loadLiveStats();
  });
})();
