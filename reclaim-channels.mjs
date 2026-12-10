#!/usr/bin/env node
// Reclaim escrow from stuck Flop testnet compute channels back to the same wallet.
//
// The official CLI exposes `channel list` and `channel finalize`.
// `finalize` is only for a force-settled channel after its challenge window.
// A channel that is still Open past sla.maxDuration (1200 blocks, about 20
// minutes on this testnet) needs computeChannel.timeout (full escrow refund
// to the same wallet). Calling finalize would fail with BadState and still
// charge a fee.
//
// PendingAck past ackWindow uses expireForceOpen. This script picks the
// matching call from on-chain state, and only refunds back to the same
// wallet. No transfers to a different address.
//
// With no channel ids, this script auto-finds this keystore's own unfinished
// channels (via the testnet explorer, then confirmed on-chain) and refunds
// those Open and past sla.maxDuration. Explicit 0x… ids may also be passed.
//
// Secrets: password is read from env FLOP_PW only, never printed or passed
// as argv. The keystore address is read from wallet.json and is never hardcoded.

import { readFile } from "node:fs/promises";
import { ApiPromise, HttpProvider, WsProvider } from "@polkadot/api";
import { Keyring } from "@polkadot/keyring";
import { cryptoWaitReady } from "@polkadot/util-crypto";
import { hexToU8a } from "@polkadot/util";

const HTTP_RPC = "https://testnet.flop.network";
const WS_RPC = "wss://testnet.flop.network";
const FLOP = 10n ** 18n;
const ACK_WINDOW_FALLBACK = 600n;
const CHANNEL_ID_RE = /^0x[0-9a-fA-F]{64}$/;

function nowStamp() {
  const d = new Date();
  const pad = (n) => String(n).padStart(2, "0");
  return `${d.getFullYear()}-${pad(d.getMonth() + 1)}-${pad(d.getDate())} ${pad(d.getHours())}:${pad(d.getMinutes())}:${pad(d.getSeconds())}`;
}

function planckToFlop(v) {
  const n = typeof v === "bigint" ? v : BigInt(v);
  const sign = n < 0n ? "-" : "";
  const a = n < 0n ? -n : n;
  const whole = a / FLOP;
  const frac = (a % FLOP).toString().padStart(18, "0").replace(/0+$/, "") || "0";
  return `${sign}${whole}.${frac}`;
}

function stateName(j, human) {
  if (human && typeof human.state === "string") return human.state;
  if (j && typeof j.state === "string") return j.state;
  if (j && j.state && typeof j.state === "object") {
    const k = Object.keys(j.state)[0];
    if (!k) return "unknown";
    return k.charAt(0).toUpperCase() + k.slice(1);
  }
  return "unknown";
}

function parseArgs(argv) {
  const out = { dryRun: false, help: false, ids: [] };
  for (const a of argv) {
    if (a === "--dry-run" || a === "--status" || a === "-n") out.dryRun = true;
    else if (a === "--help" || a === "-h") out.help = true;
    else if (a.startsWith("-")) throw new Error(`unknown argument: ${a}`);
    else out.ids.push(a);
  }
  return out;
}

function usage() {
  return `Usage: bash reclaim-channels.sh [--dry-run|--status] [CHANNEL_ID ...]

With no channel ids, finds this keystore's own unfinished channels
(explorer list, confirmed on-chain). Prints on-chain status and expiry
for each channel, then (unless --dry-run) submits the matching
computeChannel call for each one that is eligible, refunding escrow to
the same wallet.

--dry-run / --status   inspect only; no keystore password needed
live run               requires FLOP_PW and wallet.json in this folder

Do not use: flop channel finalize  (wrong state for an Open channel, burns the fee).`;
}

function shortId(id) {
  return `${id.slice(0, 6)}…${id.slice(-4)}`;
}

const EXPLORER = process.env.FLOP_EXPLORER || "https://testnet.flopscan.io";
const EXPLORER_UA = "flop-testnet-faucet-guide/1.2.1";
const TERMINAL_STATUSES = ["settled", "closed", "cancelled", "canceled", "expired", "timedout", "timed_out", "refunded"];

// Lists this wallet's channels from the testnet explorer, following pagination.
async function fetchExplorerChannels(address) {
  const rows = [];
  let offset = 0;
  for (let page = 0; page < 50; page++) {
    const url = `${EXPLORER}/api/compute-channels?agent=${encodeURIComponent(address)}&limit=100&offset=${offset}`;
    const res = await fetch(url, {
      headers: { Accept: "application/json", "User-Agent": EXPLORER_UA },
      signal: AbortSignal.timeout(20_000),
    });
    if (!res.ok) throw new Error(`explorer channel list HTTP ${res.status}`);
    const body = await res.json();
    if (body && body.error) throw new Error(`explorer channel list: ${String(body.error).slice(0, 120)}`);
    const data = Array.isArray(body?.data) ? body.data : [];
    rows.push(...data);
    const pag = body?.pagination || {};
    if (!pag.hasMore || data.length === 0) break;
    offset += data.length;
  }
  return rows;
}

// Returns the channel ids to inspect. Explicit ids win. With none, returns this
// wallet's own channels that the explorer does not mark terminal; each is then
// re-read on-chain, and only on-chain state decides eligibility and ownership.
async function resolveTargets(explicitIds, address) {
  if (explicitIds.length) return explicitIds;
  const rows = await fetchExplorerChannels(address);
  const seen = new Set();
  const out = [];
  for (const row of rows) {
    if (row.agent && row.agent !== address) continue;
    const id = String(row.channelId || row.id || "").toLowerCase();
    if (!CHANNEL_ID_RE.test(id) || seen.has(id)) continue;
    const st = String(row.status || "").toLowerCase();
    if (TERMINAL_STATUSES.includes(st)) continue;
    seen.add(id);
    out.push(id);
  }
  return out;
}

async function sleep(ms) {
  await new Promise((r) => setTimeout(r, ms));
}

async function withRetry(label, fn, attempts = 5) {
  let delay = 5000;
  let last;
  for (let i = 1; i <= attempts; i++) {
    try {
      return await fn();
    } catch (err) {
      last = err;
      const msg = String(err?.message || err).split("\n")[0];
      console.error(`  ${label} failed (${i}/${attempts}): ${msg}`);
      if (i === attempts) break;
      console.error(`  retrying in ${delay / 1000}s...`);
      await sleep(delay);
      delay = Math.min(delay * 2, 60000);
    }
  }
  throw last;
}

async function connectHttp() {
  const provider = new HttpProvider(process.env.FLOP_HTTP_RPC || HTTP_RPC);
  const api = await ApiPromise.create({ provider, noInitWarn: true });
  return api;
}

async function connectWs() {
  const timeoutMs = Number.parseInt(process.env.FLOP_RPC_TIMEOUT_MS || "120000", 10);
  const provider = new WsProvider(process.env.FLOP_WS_RPC || WS_RPC, 2_500, {}, timeoutMs);
  const api = await ApiPromise.create({ provider, noInitWarn: true });
  return api;
}

async function readKeystorePublicAddress(keystorePath) {
  const contents = await readFile(keystorePath, "utf8");
  const json = JSON.parse(contents);
  const address = json.address;
  if (!address || typeof address !== "string") {
    throw new Error("keystore has no public address field");
  }
  return { address, json };
}

async function loadPair(keystorePath, expectedAddress) {
  const passName = "FLOP_PW";
  let password = process.env[passName];
  if (!password) {
    throw new Error(`set ${passName} first:  read -s FLOP_PW && export FLOP_PW`);
  }
  await cryptoWaitReady();
  const { json } = await readKeystorePublicAddress(keystorePath);
  const keyring = new Keyring({ type: json.encoding?.content?.[1] ?? "sr25519", ss58Format: 42 });
  const pair = keyring.addFromJson(json);
  try {
    pair.decodePkcs8(password);
  } catch {
    password = "";
    throw new Error("keystore unlock failed (wrong password or damaged wallet.json)");
  }
  password = "";
  if (expectedAddress && pair.address !== expectedAddress) {
    throw new Error("unlocked keystore address does not match the file's public address");
  }
  return pair;
}

async function readAccount(api, address) {
  const account = await api.query.system.account(address);
  return {
    free: BigInt(account.data.free.toString()),
    reserved: BigInt(account.data.reserved.toString()),
  };
}

async function readHead(api) {
  const fin = await api.rpc.chain.getFinalizedHead();
  const header = await api.rpc.chain.getHeader(fin);
  return { block: BigInt(header.number.toString()) };
}

function extractChallengeEnd(j, human) {
  const state = j?.state;
  const inner = state && typeof state === "object" ? state[Object.keys(state)[0]] : null;
  const fromJson = inner?.challengeEnd ?? inner?.challenge_end ?? j?.challengeEnd;
  if (fromJson != null) return BigInt(fromJson.toString());
  const hs = human?.state;
  if (hs && typeof hs === "object") {
    const v = Object.values(hs)[0];
    const ce = v?.challengeEnd ?? v?.challenge_end;
    if (ce != null) return BigInt(String(ce).replace(/,/g, ""));
  }
  return null;
}

async function readChannel(api, id) {
  const raw = await api.query.computeChannel.channels(hexToU8a(id));
  const present = !(raw.isNone || raw.isEmpty);
  let authored = null;
  try {
    const a = await api.query.computeChannel.channelAuthoredOpenedAt(hexToU8a(id));
    if (a && a.isSome) authored = BigInt(a.unwrap().toString());
  } catch {
    // older metadata or missing map; ignore
  }
  if (!present) {
    return {
      present: false,
      authored,
      state: "missing",
      agent: null,
      escrow: null,
      openedAt: null,
      maxDuration: null,
      challengeEnd: null,
    };
  }
  const ch = raw.unwrap ? raw.unwrap() : raw;
  const human = ch.toHuman ? ch.toHuman() : null;
  const j = ch.toJSON ? ch.toJSON() : null;
  const state = stateName(j, human);
  const agent = (j && j.agent) || (human && human.agent) || null;
  let escrow = null;
  try {
    const rawEscrow = j?.escrow ?? human?.escrow;
    if (typeof rawEscrow === "string" && rawEscrow.startsWith("0x")) escrow = BigInt(rawEscrow);
    else if (rawEscrow != null) escrow = BigInt(String(rawEscrow).replace(/,/g, ""));
  } catch {
    escrow = null;
  }
  let openedAt = null;
  try {
    openedAt = BigInt((j?.openedAt ?? String(human?.openedAt || "").replace(/,/g, "")).toString());
  } catch {
    openedAt = null;
  }
  let maxDuration = null;
  try {
    const sla = j?.sla || human?.sla;
    maxDuration = BigInt(String(sla.maxDuration ?? sla.max_duration).replace(/,/g, ""));
  } catch {
    maxDuration = null;
  }
  return {
    present: true,
    authored,
    state,
    agent,
    escrow,
    openedAt,
    maxDuration,
    challengeEnd: extractChallengeEnd(j, human),
  };
}

async function quoteCall(api, method, id, address) {
  const tx = api.tx.computeChannel[method](id);
  const info = await tx.paymentInfo(address);
  return { method, fee: BigInt(info.partialFee.toString()), tx };
}

function decide(ch, block, ackWindow) {
  const st = String(ch.state);
  if (!ch.present || /missing|closed|settled|timedout|expired|refund/i.test(st)) {
    return { call: null, eligible: false, reason: "already settled, refunded, or gone" };
  }
  if (/pendingack/i.test(st)) {
    const start = ch.authored ?? ch.openedAt;
    if (start != null && ackWindow > 0n) {
      const deadline = start + ackWindow;
      if (block > deadline) {
        return { call: "expireForceOpen", eligible: true, deadline, reason: `PendingAck past ack deadline (block ${deadline})` };
      }
      return { call: "expireForceOpen", eligible: false, deadline, reason: `PendingAck; not expired until block ${deadline}` };
    }
    return { call: null, eligible: false, reason: "PendingAck, but ack deadline could not be derived" };
  }
  if (/settl/i.test(st)) {
    const deadline = ch.challengeEnd;
    if (deadline != null && block > deadline) {
      return { call: "finalize", eligible: true, deadline, reason: `force-settled, challenge window ended at block ${deadline}` };
    }
    if (deadline != null) {
      return { call: "finalize", eligible: false, deadline, reason: `force-settled; wait until block ${deadline} before finalize` };
    }
    return { call: "finalize", eligible: false, reason: "force-settled, but challengeEnd was not readable" };
  }
  if (/^open$/i.test(st)) {
    if (ch.openedAt != null && ch.maxDuration != null) {
      const deadline = ch.openedAt + ch.maxDuration;
      if (block > deadline) {
        return { call: "timeout", eligible: true, deadline, reason: `Open past maxDuration (timeout at block ${deadline})` };
      }
      return { call: "timeout", eligible: false, deadline, reason: `Open; not expired until block ${deadline}` };
    }
    return { call: null, eligible: false, reason: "Open, but openedAt or maxDuration was missing" };
  }
  return { call: null, eligible: false, reason: `unhandled state ${st}; not submitting` };
}

async function submitAndWatch(api, pair, tx, method) {
  return new Promise((resolve, reject) => {
    let unsub;
    const timer = setTimeout(() => {
      try { unsub && unsub(); } catch {}
      reject(new Error(`${method} not finalized within 180s`));
    }, 180000);
    tx.signAndSend(pair, ({ status, dispatchError }) => {
      if (dispatchError) {
        let msg = dispatchError.toString();
        if (dispatchError.isModule) {
          const meta = api.registry.findMetaError(dispatchError.asModule);
          msg = `${meta.section}.${meta.name}: ${meta.docs.join(" ")}`.trim();
        }
        clearTimeout(timer);
        try { unsub && unsub(); } catch {}
        reject(new Error(msg));
        return;
      }
      if (status.isFinalized) {
        clearTimeout(timer);
        try { unsub && unsub(); } catch {}
        resolve({ status: "finalized" });
      }
    }).then((u) => { unsub = u; }).catch((err) => {
      clearTimeout(timer);
      reject(err);
    });
  });
}

function printChannel(index, total, id, ch, block, decision, fee, address) {
  console.log("");
  console.log(`Channel ${index}/${total}  ${shortId(id)}`);
  if (!ch.present) {
    console.log("  on-chain: missing (already purged or never present)");
    console.log(`  result: ${decision.reason}`);
    return;
  }
  console.log(`  on-chain state: ${ch.state}`);
  console.log(`  agent matches keystore: ${ch.agent && address && ch.agent === address ? "yes" : "no"}`);
  console.log(`  escrow: ${ch.escrow != null ? planckToFlop(ch.escrow) : "?"} FLOP`);
  console.log(`  openedAt block: ${ch.openedAt ?? "?"}   authoredOpenedAt: ${ch.authored ?? "?"}`);
  console.log(`  maxDuration: ${ch.maxDuration ?? "?"} blocks`);
  if (decision.deadline != null) {
    const delta = decision.deadline - block;
    if (delta > 0n) {
      // ~1s block time on this testnet
      const seconds = Number(delta);
      console.log(`  expires at block ${decision.deadline}  (${delta} blocks left, ~${seconds}s)`);
    } else {
      console.log(`  expired at block ${decision.deadline}  (${-delta} blocks ago, well past expiry)`);
    }
  }
  console.log(`  recommended call: ${decision.call || "none"}`);
  console.log(`  eligibility: ${decision.reason}`);
  if (fee != null) console.log(`  live fee quote: ${planckToFlop(fee)} FLOP`);
}

async function main() {
  const args = parseArgs(process.argv.slice(2));
  if (args.help) {
    console.log(usage());
    return 0;
  }
  const ids = [];
  for (const raw of args.ids) {
    if (!CHANNEL_ID_RE.test(raw)) {
      throw new Error(`not a 32-byte 0x channel id: use <CHANNEL_ID> from channel list or the explorer`);
    }
    ids.push(raw.toLowerCase());
  }

  const keystore = process.env.FLOP_KEYSTORE || "wallet.json";
  const { address } = await readKeystorePublicAddress(keystore);

  console.log(`Flop channel reclaim  [${nowStamp()}]`);
  console.log(args.dryRun
    ? "Mode: dry-run / status only (no transaction will be sent)"
    : "Mode: live reclaim (will submit timeout/expire/finalize only for eligible channels on this keystore)");

  const api = await withRetry("RPC connect", connectHttp);
  try {
    const chain = (await api.rpc.system.chain()).toString();
    const head = await withRetry("finalized head", () => readHead(api));
    const acct = await withRetry("balance", () => readAccount(api, address));
    const ackWindow = (() => {
      try {
        const c = api.consts.computeChannel;
        const v = c.ackWindow ?? c.forceOpenAckBlocks ?? c.ackWindowBlocks;
        return v != null ? BigInt(v.toString()) : ACK_WINDOW_FALLBACK;
      } catch {
        return ACK_WINDOW_FALLBACK;
      }
    })();

    console.log(`RPC: ${process.env.FLOP_HTTP_RPC || HTTP_RPC}  chain: ${chain}`);
    console.log(`finalized block: ${head.block}`);
    console.log(`wallet free: ${planckToFlop(acct.free)} FLOP   reserved: ${planckToFlop(acct.reserved)} FLOP`);
    console.log("(escrow is held by the channel pallet, not in reserved)");
    console.log(args.ids.length
      ? `Targets: ${ids.length} explicit channel id(s)`
      : "Targets: auto-detect this keystore's own unfinished channels (explorer, confirmed on-chain)");

    let targets;
    try {
      targets = await withRetry("channel discovery", () => resolveTargets(ids, address));
    } catch (err) {
      console.log("");
      console.log(`Auto-detect failed: ${String(err?.message || err).split("\n")[0]}`);
      console.log("Pass the channel id(s) explicitly instead: bash reclaim-channels.sh [--dry-run] <CHANNEL_ID>");
      return 1;
    }
    if (!targets.length) {
      console.log("");
      console.log(args.ids.length
        ? "None of the given ids could be used."
        : "No unfinished channels found for this keystore. If a channel is missing from the explorer, pass its <CHANNEL_ID> explicitly.");
      return 0;
    }

    const snapshots = [];
    for (let i = 0; i < targets.length; i++) {
      const id = targets[i];
      const ch = await withRetry(`channel ${i + 1}/${targets.length}`, () => readChannel(api, id));
      const decision = decide(ch, head.block, ackWindow);
      let fee = null;
      if (decision.call && api.tx.computeChannel?.[decision.call]) {
        try {
          const q = await withRetry(`${decision.call} fee quote`, () => quoteCall(api, decision.call, id, address));
          fee = q.fee;
        } catch (err) {
          console.error(`  fee quote unavailable: ${String(err.message || err).split("\n")[0]}`);
        }
      }
      if (ch.present && ch.agent && ch.agent !== address) {
        decision.call = null;
        decision.eligible = false;
        decision.reason = "refusing: on-chain agent is not this keystore";
      }
      printChannel(i + 1, targets.length, id, ch, head.block, decision, fee, address);
      snapshots.push({ id, ch, decision, fee });
    }

    if (args.dryRun) {
      console.log("");
      const ready = snapshots.filter((s) => s.decision.eligible);
      const blocked = ready.filter((s) => s.fee != null && s.fee > acct.free);
      if (blocked.length) {
        console.log("Status: at least one channel is past expiry, but the live fee quote is higher than the free balance.");
        console.log("The fee is paid from free FLOP before the escrow is refunded, so a live run would be rejected until fees drop or free balance covers one fee.");
        console.log("Re-run --dry-run later; when the quote is under the free balance, run without --dry-run.");
        return 0;
      }
      if (ready.length) {
        console.log("Status: at least one channel is past expiry and looks reclaimable. Re-run without --dry-run to submit.");
      } else {
        console.log("Status: nothing to submit right now. If a channel is not expired yet, retry after the block/time printed above.");
      }
      return 0;
    }

    const toSubmit = snapshots.filter((s) => s.decision.eligible && s.decision.call);
    if (!toSubmit.length) {
      console.log("");
      console.log("Nothing to submit. If a channel is not expired yet, retry after the block/time printed above.");
      return 0;
    }

    const pair = await loadPair(keystore, address);
    let ws;
    try {
      ws = await withRetry("WSS connect", connectWs);
      let submitted = 0;
      let skippedFee = 0;
      for (const s of toSubmit) {
        const fresh = await withRetry(`re-read ${shortId(s.id)}`, () => readChannel(ws, s.id));
        const head2 = await readHead(ws);
        const decision = decide(fresh, head2.block, ackWindow);
        if (!decision.eligible || !decision.call) {
          console.log("");
          console.log(`Skipping ${shortId(s.id)}: ${decision.reason}`);
          continue;
        }
        if (fresh.agent !== address) {
          console.log("");
          console.log(`Skipping ${shortId(s.id)}: agent is not this keystore`);
          continue;
        }
        const q = await withRetry(`${decision.call} fee quote`, () => quoteCall(ws, decision.call, s.id, address));
        const bal = await readAccount(ws, address);
        console.log("");
        console.log(`Submitting computeChannel.${decision.call} for ${shortId(s.id)}`);
        console.log(`  fee quote now: ${planckToFlop(q.fee)} FLOP   free: ${planckToFlop(bal.free)} FLOP   escrow: ${fresh.escrow != null ? planckToFlop(fresh.escrow) : "?"} FLOP`);
        if (q.fee > bal.free) {
          console.log("  STOPPED for this channel: fee is higher than free balance.");
          console.log("  The fee is charged from free FLOP before escrow is returned. Try again when the quote is lower.");
          skippedFee += 1;
          continue;
        }
        const result = await submitAndWatch(ws, pair, q.tx, decision.call);
        submitted += 1;
        console.log(`  included: ${result.status}`);
        const after = await readAccount(ws, address);
        console.log(`  wallet free now: ${planckToFlop(after.free)} FLOP`);
      }

      const finalBal = await readAccount(ws, address);
      const finalHead = await readHead(ws);
      console.log("");
      console.log(`Done. finalized block ${finalHead.block}. free: ${planckToFlop(finalBal.free)} FLOP  reserved: ${planckToFlop(finalBal.reserved)} FLOP`);
      if (skippedFee && !submitted) return 2;
      return 0;
    } finally {
      try { if (ws) await ws.disconnect(); } catch {}
    }
  } finally {
    try { await api.disconnect(); } catch {}
  }
}

main()
  .then((code) => process.exit(code ?? 0))
  .catch((err) => {
    console.error(`fatal: ${String(err?.message || err).split("\n")[0]}`);
    process.exit(1);
  });
