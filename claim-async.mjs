#!/usr/bin/env node
// Async Flop testnet faucet claim, for your own terminal and your own IP.
//
// Why async: the sync claim gets 503 faucet_busy when the queue is full,
// so the old loop had to send fresh attempts for hours (73, 256, ...).
// The async lane is the faucet's own queue: send ONE signed claim with
// "async": true, get a 202 + receipt, then poll the status endpoint
// until it lands, fails, or hits cooldown. A timeout or lost reply
// resends the SAME nonce — it never pays twice.
//
// Refill is no longer flat 10. Live /limits (checked 2026-12-12):
// refillFlop 10 (the floor), refillSpendMultiplier 2,
// rolling24HourCapFlop 1000, minimumRefillSpendFlop 0.425,
// cooldownSeconds 86400, 3 grants per IP per day.
// So spend on inference BEFORE claiming if you want more than 10:
// spending just over 5 FLOP should already beat the floor.
//
// Usage:
//   read -s FLOP_PW && export FLOP_PW
//   bash claim-loop.sh              # async claim, then poll
//   bash claim-loop.sh --dry-run    # check chain/limits, sign, no POST
//   bash claim-loop.sh --nonce <n>  # reconcile a previous claim
//
// Password comes from FLOP_PW only. It is never printed, logged, or
// sent anywhere. The claim signature and the status receipt are not
// printed either; the receipt is saved in .claim-async-state.json
// (mode 600) so Ctrl-C + rerun can resume polling the same claim.

import { readFileSync, writeFileSync, chmodSync, existsSync } from 'node:fs';
import { Keyring } from '@polkadot/keyring';
import { cryptoWaitReady } from '@polkadot/util-crypto';

const FLOP_GENESIS =
  '0x918abd58fb16306b30ef3886514cfaebffecb4de43e82b6f8ec4795c43cfd800';
const FAUCET_URL = (process.env.FLOP_FAUCET_URL ||
  'https://faucet.flop.network').replace(/\/+$/, '');
const KEYSTORE = process.env.FLOP_KEYSTORE || 'wallet.json';
const STATE_FILE = process.env.FLOP_CLAIM_STATE || '.claim-async-state.json';

const args = process.argv.slice(2);
const dryRun = args.includes('--dry-run');
const nonceArgIdx = args.indexOf('--nonce');
const nonceArg = nonceArgIdx >= 0 ? args[nonceArgIdx + 1] : null;

if (args.includes('--help') || args.includes('-h')) {
  console.log(`Async Flop faucet claim

  read -s FLOP_PW && export FLOP_PW
  bash claim-loop.sh [--dry-run] [--nonce <previous-nonce>]

Env: FLOP_PW (required), FLOP_KEYSTORE (default wallet.json),
     FLOP_FAUCET_URL (default https://faucet.flop.network)

Spend on inference first if you want more than the 10 FLOP floor:
refill scales at 2x spend, rolling 24h cap 1000, min spend 0.425.`);
  process.exit(0);
}

function sleep(ms) {
  return new Promise((resolve) => setTimeout(resolve, ms));
}

function stamp() {
  return new Date().toTimeString().slice(0, 8);
}

async function fetchJson(path, init = {}, timeoutMs = 30000) {
  const ctrl = new AbortController();
  const timer = setTimeout(() => ctrl.abort(), timeoutMs);
  try {
    const res = await fetch(FAUCET_URL + path, {
      ...init,
      signal: ctrl.signal,
      redirect: 'error',
      headers: { Accept: 'application/json', ...(init.headers || {}) },
    });
    const text = await res.text();
    let data = null;
    try { data = JSON.parse(text); } catch { /* normalized by caller */ }
    return {
      ok: res.ok,
      status: res.status,
      data,
      retryAfter: res.headers.get('retry-after'),
    };
  } finally {
    clearTimeout(timer);
  }
}

function retryAfterSeconds(result) {
  const d = result.data || {};
  if (Number.isFinite(Number(d.retryAfterSeconds))) {
    return Number(d.retryAfterSeconds);
  }
  if (/^\d+$/.test(String(result.retryAfter || ''))) {
    return Number(result.retryAfter);
  }
  return null;
}

function saveState(state) {
  try {
    writeFileSync(STATE_FILE, JSON.stringify(state, null, 2) + '\n',
      { mode: 0o600 });
    chmodSync(STATE_FILE, 0o600);
  } catch { /* resume is a convenience, not a requirement */ }
}

function loadState() {
  try {
    if (!existsSync(STATE_FILE)) return null;
    return JSON.parse(readFileSync(STATE_FILE, 'utf8'));
  } catch {
    return null;
  }
}

// Normalize a claim POST / status answer the same way FruitFLOP does.
function normalize(httpStatus, data) {
  const body = (data && typeof data === 'object') ? data : {};
  const reason = typeof body.reason === 'string' ? body.reason : '';
  const statusText = typeof body.status === 'string' ? body.status : '';
  const out = {
    outcome: 'refused',
    reason,
    error: typeof body.error === 'string' ? body.error.slice(0, 240) : '',
    amount: body.amount ?? null,
    txHash: /^0x[0-9a-fA-F]{64}$/.test(String(body.txHash || ''))
      ? String(body.txHash) : null,
    receipt: (typeof body.receipt === 'string' &&
      body.receipt.length >= 8 && body.receipt.length <= 512 &&
      !/\s/.test(body.receipt)) ? body.receipt : null,
    nextEligibleAt: body.nextEligibleAt || body.details?.nextEligibleAt ||
      body.nextFreeAt || body.details?.nextFreeAt || null,
  };
  if ((httpStatus >= 200 && httpStatus < 300) &&
      (body.success === true || statusText === 'included' ||
       statusText === 'finalized')) {
    out.outcome = 'landed';
  } else if (httpStatus === 202 && out.receipt) {
    out.outcome = 'pending';
  } else if (statusText === 'pending' || statusText === 'queued' ||
             statusText === 'processing' || httpStatus === 202) {
    out.outcome = 'pending';
  } else if (reason === 'transfer_failed' || statusText === 'failed') {
    out.outcome = 'failed';
  } else if (['ip_cooldown', 'agent_daily_cap', 'daily_cap']
      .includes(reason)) {
    out.outcome = 'cooldown';
  } else if (httpStatus === 401 || httpStatus === 403 ||
             httpStatus === 404) {
    out.outcome = 'receipt_rejected';
    out.reason = reason || 'receipt_rejected';
  } else if (httpStatus === 503 || httpStatus === 429) {
    out.outcome = reason === 'faucet_busy' || httpStatus === 503
      ? 'busy' : 'rate_limited';
    if (httpStatus === 429) out.outcome = 'rate_limited';
  } else if (httpStatus >= 500 || httpStatus === 408) {
    out.outcome = 'unknown';
  } else if (httpStatus >= 200 && httpStatus < 300) {
    out.outcome = 'unknown';
    out.error = out.error || 'incomplete funding response';
  }
  return out;
}

async function main() {
  const password = process.env.FLOP_PW;
  if (!password) {
    console.error('Set the keystore password first (it will not be echoed):');
    console.error('  read -s FLOP_PW && export FLOP_PW');
    console.error('Then run: bash claim-loop.sh');
    process.exit(1);
  }
  if (!existsSync(KEYSTORE)) {
    console.error(`missing keystore: ${KEYSTORE}`);
    process.exit(1);
  }

  // 1. Check the faucet is bound to Flop testnet, and learn the live
  //    refill terms, before signing anything.
  const chain = await fetchJson('/chain', { method: 'GET' }, 10000);
  if (!chain.ok || chain.data?.network !== 'testnet' ||
      String(chain.data?.genesisHash || '').toLowerCase() !== FLOP_GENESIS) {
    console.error('Faucet chain check failed — nothing was submitted.');
    process.exit(1);
  }
  const limits = await fetchJson('/limits', { method: 'GET' }, 10000)
    .catch(() => null);
  const agent = limits?.data?.faucet?.agent;
  if (agent) {
    console.log(
      `Faucet refill: floor ${agent.refillFlop} FLOP, ` +
      `${agent.refillSpendMultiplier}x spend, ` +
      `rolling 24h cap ${agent.rolling24HourCapFlop} FLOP, ` +
      `min spend ${agent.minimumRefillSpendFlop} FLOP`);
    console.log(
      `Pending grants: ${limits.data.faucet.pendingGrants}, ` +
      `queue waiting: ${limits.data.faucet.agent?.queue?.waiting ??
        limits.data.faucet.queue?.waiting ?? '?'}`);
  }
  if (chain.data.asyncClaims !== true) {
    console.error(
      'Faucet does not advertise async claims right now. ' +
      'Nothing was submitted; try again later, or use the official CLI.');
    process.exit(1);
  }

  // 2. Unlock the wallet locally. Type comes from the keystore itself
  //    (sr25519 / ed25519 / ecdsa), defaulting to sr25519.
  await cryptoWaitReady();
  const json = JSON.parse(readFileSync(KEYSTORE, 'utf8'));
  const type = json.encoding?.content?.[1] || 'sr25519';
  const keyring = new Keyring({ type, ss58Format: 42 });
  const pair = keyring.addFromJson(json);
  try {
    pair.unlock(password);
  } catch {
    console.error('STOP: wrong password or unreadable keystore.');
    process.exit(1);
  }
  const address = pair.address;
  console.log(`Wallet: ${address} (${type})`);

  // 3. One nonce for this claim, forever. Resume a saved pending claim
  //    for this wallet instead of sending a new one.
  const saved = loadState();
  let nonce = nonceArg;
  let receipt = null;
  if (!nonce && saved?.address === address && saved?.status === 'pending' &&
      saved?.nonce) {
    nonce = String(saved.nonce);
    receipt = saved.receipt || null;
    console.log(`Resuming saved claim, nonce ${nonce} — not a new claim.`);
  }
  if (!nonce) nonce = Date.now().toString();
  if (!/^(0|[1-9][0-9]{0,18})$/.test(nonce)) {
    console.error(`invalid nonce: ${nonce}`);
    process.exit(1);
  }

  const message =
    `flop-faucet-agent/v1|${FLOP_GENESIS}|${address}|${nonce}`;
  const signed = pair.sign(new TextEncoder().encode(message));
  const signature = '0x' + Buffer.from(signed).toString('hex');
  pair.lock();

  if (dryRun) {
    console.log(`Dry run OK. Nonce ${nonce}, message signed locally.`);
    console.log('Nothing was submitted. Run without --dry-run to claim.');
    return;
  }

  saveState({ address, nonce, receipt, status: 'pending',
    startedAt: new Date().toISOString() });

  // 4. Submit once (async), then poll the receipt. Busy / rate-limited /
  //    unknown answers resend the SAME nonce after the faucet's wait.
  let attempt = 0;
  for (;;) {
    if (!receipt) {
      attempt++;
      let result;
      try {
        const res = await fetchJson('/v1/testnet/agent-claims', {
          method: 'POST',
          headers: { 'Content-Type': 'application/json' },
          body: JSON.stringify({ address, nonce, signature, async: true }),
        });
        result = { ...normalize(res.status, res.data),
          status: res.status, retryAfter: retryAfterSeconds(res) };
      } catch (e) {
        result = { outcome: 'unknown', status: 0, reason: '',
          error: String(e?.message || e), retryAfter: null };
      }
      if (result.outcome !== 'busy' &&
          result.outcome !== 'rate_limited') {
        console.log(
          `[${stamp()}] attempt ${attempt} "status": ${result.status} ` +
          `"reason": "${result.reason || result.outcome}"`);
      }

      if (result.outcome === 'landed') {
        saveState({ address, nonce, status: 'landed',
          amount: result.amount, txHash: result.txHash });
        console.log('*** GRANT LANDED ***' +
          (result.amount !== null ? ` +${result.amount} FLOP` : '') +
          (result.txHash ? ` tx ${result.txHash}` : ''));
        return;
      }
      if (result.outcome === 'pending' && result.receipt) {
        receipt = result.receipt;
        saveState({ address, nonce, receipt, status: 'pending',
          startedAt: new Date().toISOString() });
        console.log('Queued by the faucet. Polling status — ' +
          'Ctrl-C is safe, rerun resumes this same claim.');
        const wait = Math.max(3, Math.min(60, result.retryAfter || 10));
        await sleep(wait * 1000);
        continue;
      }
      if (result.outcome === 'busy' || result.outcome === 'rate_limited') {
        // Busy: retry sooner than the faucet's 30s+ hint, but stay
        // above the 10s per-IP cooldown in /limits so we do not trip
        // a rate limit. Override with FLOP_CLAIM_BUSY_WAIT=<seconds>.
        // Rate-limited: always honor the faucet's wait, plus 15s.
        const busyWait = Math.max(11,
          Number(process.env.FLOP_CLAIM_BUSY_WAIT) || 12);
        const wait = result.outcome === 'rate_limited'
          ? (result.retryAfter ?? 60) + 15 : busyWait;
        console.log(
          `[${stamp()}] attempt ${attempt} "status": ${result.status} ` +
          `"reason": "${result.reason || result.outcome}" ` +
          `waiting ${wait}s`);
        await sleep(wait * 1000);
        continue;
      }
      if (result.outcome === 'unknown') {
        console.log('Outcome unknown — waiting 15s, then resending ' +
          'the same nonce. It never pays twice.');
        await sleep(15000);
        continue;
      }
      // Definite refusal: cooldown, spend requirement, or other.
      saveState({ address, nonce, status: result.outcome,
        reason: result.reason, nextEligibleAt: result.nextEligibleAt });
      console.error(`STOP: ${result.reason || result.outcome}` +
        (result.error ? ` — ${result.error}` : '') +
        (result.nextEligibleAt
          ? `\nNext claim after ${result.nextEligibleAt}` : ''));
      if (result.reason === 'agent_spend_missing' ||
          result.reason === 'spend_required') {
        console.error('Refill needs finalized inference spend since ' +
          'the last grant. Farm first, then claim.');
      }
      process.exit(1);
    }

    // Poll the queued claim's status with the receipt as Bearer token.
    let statusResult;
    try {
      const res = await fetchJson('/v1/testnet/agent-claims/status', {
        method: 'GET',
        headers: { Authorization: 'Bearer ' + receipt },
      }, 15000);
      statusResult = { ...normalize(res.status, res.data),
        status: res.status, retryAfter: retryAfterSeconds(res) };
    } catch (e) {
      statusResult = { outcome: 'unknown', status: 0,
        error: String(e?.message || e), retryAfter: null };
    }
    console.log(
      `[${stamp()}] status: HTTP ${statusResult.status} ` +
      `${statusResult.outcome}` +
      `${statusResult.reason ? ' ' + statusResult.reason : ''}`);

    if (statusResult.outcome === 'landed') {
      saveState({ address, nonce, status: 'landed',
        amount: statusResult.amount, txHash: statusResult.txHash });
      console.log('*** GRANT LANDED ***' +
        (statusResult.amount !== null
          ? ` +${statusResult.amount} FLOP` : '') +
        (statusResult.txHash ? ` tx ${statusResult.txHash}` : ''));
      return;
    }
    if (statusResult.outcome === 'failed' ||
        statusResult.outcome === 'cooldown') {
      saveState({ address, nonce, status: statusResult.outcome,
        reason: statusResult.reason,
        nextEligibleAt: statusResult.nextEligibleAt });
      console.error(`STOP: ${statusResult.reason || statusResult.outcome}` +
        (statusResult.nextEligibleAt
          ? `\nNext claim after ${statusResult.nextEligibleAt}` : ''));
      process.exit(1);
    }
    if (statusResult.outcome === 'receipt_rejected') {
      // Receipt no longer answers: reconcile the same nonce by
      // resubmitting it. Never a new nonce.
      console.log('Receipt no longer answers — resubmitting the ' +
        'same nonce to reconcile…');
      receipt = null;
      saveState({ address, nonce, receipt: null, status: 'pending' });
      await sleep(15000);
      continue;
    }
    const wait = Math.max(3, Math.min(60, statusResult.retryAfter || 15));
    await sleep(wait * 1000);
  }
}

main().catch((e) => {
  console.error('STOP:', e?.message || e);
  process.exit(1);
});
