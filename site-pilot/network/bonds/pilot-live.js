/* Prepared pilot reader for eph.money. Not deployed.
   Set PILOT.registry after the capped bond pilot is deployed.
   Until then the panel says the pilot is not deployed. */
(function () {
  "use strict";

  var PILOT = {
    rpcUrl: "https://ethereum-rpc.publicnode.com",
    registry: "",
    insurance: "",
    timelock: ""
  };

  var SEL = {
    bondCap: "0x94ab0162",
    totalBonded: "0x44d96e95",
    totalSlashed: "0xa201bbdd"
  };

  function isAddr(a) {
    return typeof a === "string" && /^0x[0-9a-fA-F]{40}$/.test(a);
  }

  function fmt(weiHex) {
    var v = BigInt(weiHex);
    var whole = v / 10n ** 18n;
    return whole.toString().replace(/\B(?=(\d{3})+(?!\d))/g, ",");
  }

  async function rpc(method, params) {
    var res = await fetch(PILOT.rpcUrl, {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({ jsonrpc: "2.0", id: 1, method: method, params: params })
    });
    var body = await res.json();
    if (body.error) throw new Error(body.error.message || "rpc error");
    return body.result;
  }

  function setText(id, text) {
    var el = document.getElementById(id);
    if (el) el.textContent = text;
  }

  function panelHtml() {
    return (
      '<section class="panel" id="bond-pilot-panel" style="margin:14px auto;max-width:1100px;padding:16px 18px">' +
      '<div style="display:flex;justify-content:space-between;gap:12px;align-items:center;flex-wrap:wrap">' +
      '<h3 style="font-size:17px;font-weight:700;margin:0">Capped bond pilot</h3>' +
      '<span class="pill amber" id="bond-pilot-pill">Pilot prepared, not deployed</span></div>' +
      '<p style="font-size:13px;line-height:1.5;margin:8px 0 12px">Pilot cap 100,000 $EPH. Only allowlisted wallets can bond at first. ' +
      "Slashing waits 48 hours in the timelock and then a 3 day notice, and one slash can take at most half of a role bond. " +
      "Slashed $EPH goes to the insurance reserve. This pilot has not had an independent security review.</p>" +
      '<div style="display:grid;grid-template-columns:repeat(auto-fit,minmax(180px,1fr));gap:12px">' +
      '<div><div style="font-size:12px;opacity:.75">Pilot cap</div><div id="bond-pilot-cap" style="font-weight:700">100,000 $EPH</div></div>' +
      '<div><div style="font-size:12px;opacity:.75">Total bonded</div><div id="bond-pilot-bonded" style="font-weight:700">Not deployed</div></div>' +
      '<div><div style="font-size:12px;opacity:.75">Slashed to insurance</div><div id="bond-pilot-slashed" style="font-weight:700">Not deployed</div></div>' +
      "</div>" +
      '<p id="bond-pilot-status" style="font-size:12.5px;margin:10px 0 0">Pilot. Not live. No bond transaction is sent from this page.</p>' +
      "</section>"
    );
  }

  async function refresh() {
    if (!isAddr(PILOT.registry)) return;
    try {
      var code = await rpc("eth_getCode", [PILOT.registry, "latest"]);
      if (!code || code === "0x") throw new Error("no code");
      var cap = await rpc("eth_call", [{ to: PILOT.registry, data: SEL.bondCap }, "latest"]);
      var bonded = await rpc("eth_call", [{ to: PILOT.registry, data: SEL.totalBonded }, "latest"]);
      var slashed = await rpc("eth_call", [{ to: PILOT.registry, data: SEL.totalSlashed }, "latest"]);
      setText("bond-pilot-cap", fmt(cap) + " $EPH");
      setText("bond-pilot-bonded", fmt(bonded) + " $EPH");
      setText("bond-pilot-slashed", fmt(slashed) + " $EPH");
      setText("bond-pilot-pill", "Pilot live read");
      setText("bond-pilot-status", "Pilot. Live read from the pilot registry. Writes stay off on this page.");
      var locked = document.getElementById("tele-locked");
      if (locked) locked.textContent = fmt(bonded) + " $EPH";
      var lockedNote = locked && locked.parentElement ? locked.parentElement.querySelector(".tele-s") : null;
      if (lockedNote) lockedNote.textContent = "Pilot registry total bonded, including bonds in the 7 day withdrawal wait";
    } catch (err) {
      setText("bond-pilot-status", "Pilot read failed. No live bonded total is shown.");
      setText("bond-pilot-bonded", "Unavailable");
      setText("bond-pilot-slashed", "Unavailable");
    }
  }

  function mount() {
    if (document.getElementById("bond-pilot-panel")) return;
    var host = document.getElementById("bond-console-link");
    if (host) host.insertAdjacentHTML("afterend", panelHtml());
    else {
      var app = document.getElementById("app");
      if (app) app.insertAdjacentHTML("beforebegin", panelHtml());
      else document.body.insertAdjacentHTML("afterbegin", panelHtml());
    }
    refresh();
  }

  if (document.readyState === "loading") document.addEventListener("DOMContentLoaded", mount);
  else mount();
})();
