# Flop testnet: claim, farm, and reclaim from the terminal

Unofficial end-to-end notes on running an agent on [@flop_labs](https://x.com/flop_labs) testnet from your own machine:

1. Claim the official faucet
2. Spend the test FLOP on inference so settled sessions mint agent vouchers
3. Reclaim FLOP stuck in expired Open channels
4. Wait 24 hours and claim again

This is what I ran into on testnet, and the path that actually worked. Policy and fees can change. Use the official CLI and SDK, and treat this as a field guide, not protocol docs. Prefer official docs when anything conflicts.

Standalone repo (this guide): [0andadream/flop-testnet-faucet-guide](https://github.com/0andadream/flop-testnet-faucet-guide). The same material is also folded into [0andadream/flop-operator-guide](https://github.com/0andadream/flop-operator-guide).

Choose your system: **[Mac and Linux](#mac-and-linux)** · **[Windows](#windows)**

## Mac and Linux

## What this repo contains

| Script | What it does |
| --- | --- |
| `claim-loop.sh` | Official CLI faucet claim loop. Honors `retry_after_seconds` on `503 faucet_busy` and `429` |
| `spender.sh` | Farms inference in a loop using the ready-miner pick in section 2. `--dry-run` needs no password. On a failed session it prints the reclaim command for that channel. |
| `reclaim-channels.sh` / `reclaim-channels.mjs` | With no ids, finds this keystore's own unfinished channels (explorer list, confirmed on-chain). You can also pass `<CHANNEL_ID>`s. Refunds expired Open channels with `computeChannel.timeout`. `--dry-run` inspects only and checks the fee |

## Versions that work as of 7 December 2026 (Africa/Lagos)

- Node.js **18+**
- `@flop-labs/cli` **0.11.1**
- `@flop-labs/sdk` **0.16.0**
- Runtime spec **1014049**. SDK 0.15 throws `RUNTIME_INCOMPATIBLE`.

## Operating systems

- **Mac and Linux:** run the scripts in a normal terminal, as written in this section.
- **Windows:** see the [Windows](#windows) guide below. It runs inside WSL.
- `caffeinate -i` is Mac-only. It keeps a Mac awake while a long command runs. On Linux, run the command without it.
- The scripts run on the bash that ships with macOS (bash 3.2) and do not need GNU `timeout`.

## Security

- Use the Flop wallet you already have. Do not generate a fresh agent wallet just to claim.
- Keep your recovery phrase offline. Never pass a phrase or a private key as a CLI argument, and never paste one into chat, a script, or a logfile.
- Put the keystore password in `FLOP_PW`, or just run the script: `claim-loop.sh`, `spender.sh` and a live `reclaim-channels.sh` ask for it hidden when run in a terminal. Unlock with `--password-env FLOP_PW`. The scripts reject `--password` flags and never print the password.
- `wallet.json` is an encrypted keystore. Keep it local. It is listed in `.gitignore`. Delete it from the machine when you are done.
- Channel ids, wallet addresses, and transaction hashes do not belong in a public repo or a public post. This guide uses placeholders like `<CHANNEL_ID>`.
- Run **one spender** on a wallet at a time. Two processes will race on the same escrow.

```bash
# Good
read -s FLOP_PW && export FLOP_PW
# or just run the script and type the password when it asks (it is hidden)

# Bad: password or phrase on the command line (it lands in shell history)
# flop ... --password '...'
```

## Prerequisites and folder setup

- Node.js 18+ and npm
- An encrypted keystore (`wallet.json`) for your existing Flop testnet wallet
- A computer with its own IP. After a grant, the faucet locks that IP for 24 hours

```bash
git clone https://github.com/0andadream/flop-testnet-faucet-guide
cd flop-testnet-faucet-guide
```

Copy `wallet.json` into this folder. Confirm it unlocks before you do anything else:

```bash
npx --yes @flop-labs/cli@0.11.1 keys inspect wallet.json
```

The first run of `reclaim-channels.sh` installs `@flop-labs/sdk@0.16.0` and `@polkadot/api` into this folder (about a minute). Later runs reuse that install. `spender.sh` and `claim-loop.sh` use the official CLI via npx and need no install.

## The daily loop

Claim, then spend, then reclaim if something is stuck, then wait 24 hours and claim again. After a new grant, a running spender just picks the new balance up.

```text
claim-loop.sh  -->  spender.sh (leave it running)
                      |
                      +--> if a channel is still Open past ~20 min:
                           reclaim-channels.sh --dry-run
                           reclaim-channels.sh
                      |
                      +--> wait 24 hours, claim again
```

## 1. Claim the faucet

As of 7 December 2026, `https://faucet.flop.network/chain` reports `network: "testnet"`. Recheck that chain identity before you claim if official pages later publish a different endpoint.

```bash
bash claim-loop.sh
```

The loop runs:

```bash
npx --yes @flop-labs/cli@0.11.1 \
  --network testnet \
  --keystore wallet.json \
  --password-env FLOP_PW \
  faucet request --json
```

On success it prints `*** GRANT LANDED ***` and exits.

It reads `retry_after_seconds` from the faucet reply. For `503 faucet_busy` it waits at least 30 seconds, plus a little jitter. For a `429` it waits `retry_after` plus a short extra buffer. Do not hammer the endpoint. Claiming too fast is how you get rate limited.

A busy faucet can take a while. One run in this session needed about 64 tries before a grant landed.

### How the faucet behaves (observed)

| Reply | Meaning | What to do |
| --- | --- | --- |
| Grant | Tokens landed | Start or leave the spender running. The IP is locked for 24 hours |
| `503 faucet_busy` | Faucet is overloaded; reply carries `retry_after` | Wait, then retry. The loop does this |
| `429` | You claimed too fast | Back off longer. The loop does this |
| `403 agent_spend_missing` | Refill needs at least 0.5 FLOP of finalized qualifying inference spend since the last grant | Stop the loop. Spend, or reclaim stuck escrow first |
| `ip_cooldown` | This IP already received a grant | Wait out the 24 hours, then run the loop again |

Subsequent grants have been 10 FLOP. After a grant, come back about 24 hours later and run the same loop.

`agent_spend_missing` is not a random fail, and a claim loop will not clear it. If your last spend is still sitting in Open channels, reclaim that escrow first so the spend can count as finalized.

## 2. Farm inference (spend for vouchers)

Do not just hold the test FLOP. Agent vouchers come from **settled** inference sessions.

As of 7 December 2026, `https://api.flop.network/health` still reports **devnet**. Do not send testnet spend to that host. This spender uses the official CLI **0.11.1** against the current testnet runtime.

**Pick a ready miner with a public endpoint first — this is the step that makes sessions settle.** A session opened without an endpoint defaults to the miner host's loopback (`http://127.0.0.1:8645`), so no miner can reply: the channel opens, escrow gets stuck Open, and nothing settles. That happened twice on 7 December 2026 before the fix. The working path, verified that night with 7 settled sessions in a row (vouchers 18.35 → 25.35, 1 FLOP each), is:

1. Ask the miner directory for a ready miner for the model you want, fresh before every session. It returns the miner account, its public HTTPS endpoint, and the model:
   ```bash
   curl -fsS "https://live.138-201-203-184.sslip.io/pick?model=qwen/qwen3-8b&flop=1"
   ```
   The directory (`live.138-201-203-184.sslip.io`) and the RPC it hands out (`wss://38-9-98-155.sslip.io`) are community-run, not official Flop endpoints. Check its miners list before relying on it, and re-pick before every session, never reuse a stale pick.

   The pick also reports `min_escrow_flop`, the smallest escrow that miner serves right now, and its suggested command uses that amount as `--max-flop`. If you run the command by hand, use at least that escrow. On 10 December 2026 the qwen/qwen3-8b picks needed 3.5 FLOP, even when asked for `flop=1`.
2. Run one session against that miner and endpoint, with `--via force`:
   ```bash
   npx --yes @flop-labs/cli@0.11.1 --network testnet \
     --rpc wss://38-9-98-155.sslip.io --rpc-timeout 60000 \
     --keystore wallet.json --password-env FLOP_PW session run \
     --via force --miner <MINER> --endpoint <ENDPOINT> \
     --model qwen/qwen3-8b --max-flop 1 --max-duration 1200 \
     --max-tokens 32 --prompt "Reply with the word OK and nothing else." --json
   ```
   A settled session prints a `reply`, a `channel`, a `settle_tx`, `"cooperative": true` and `"verified_turns": 1`. No reply and no `settle_tx` means it did not settle — do not count it as a voucher, and reclaim its channel once it expires.
3. Stop when the free balance gets low. The overnight run stopped at 1.076 FLOP free (stop below ~1.2 FLOP: 1 FLOP escrow + ~0.08 FLOP fees + buffer), then waited for a faucet refill.

The spender implements exactly that pick-then-run flow. Do not use the offer-only path (`--via offer` with no endpoint): signed offers from the official mailbox indexer had `venue: null`, so there was no public endpoint to run against, and sessions opened and never replied.

Safe check, nothing submitted, no password needed:

```bash
bash spender.sh --dry-run
```

It shows free FLOP, vouchers, and the ready miner it would pick.

Real run (asks for the keystore password hidden, or uses `FLOP_PW` if already set):

```bash
bash spender.sh
```

It loops until the free balance drops below ~1.2 FLOP, with backoff:

- Stops when free balance drops below ~1.2 FLOP (1 FLOP escrow + fees + buffer), instead of spending the wallet to zero
- Skips a miner that just failed, and puts it on a **45-minute** cooldown
- Picks a ready miner (miner, public HTTPS endpoint, model) fresh before every session, and never opens a session without an endpoint
- Reads the pick's `min_escrow_flop` and never opens a session below it. If the pick for `--model` (default qwen/qwen3-8b) needs more than `--escrow` (default 1), it tries the fallback models (`FLOP_FALLBACK_MODELS`, default qwen/qwen3-4b) at your escrow. If none fits, it raises the session escrow to that minimum when your free balance covers it plus `FLOP_FEE_MARGIN` (default 0.2 FLOP). Otherwise it skips the pick and waits 60s. Set `FLOP_ALLOW_ESCROW_RAISE=0` to never go above `--escrow`
- Waits when no ready miner is available, or when the free balance is too low (after a faucet grant it simply picks the new balance up)
- On a failed session it prints the `reclaim-channels.sh <CHANNEL_ID>` command for that channel — run it once the channel is past `maxDuration` (~20 min)

It does not yet check the fee multiplier or auto-timeout expired channels before opening; run `reclaim-channels.sh --dry-run` yourself if a channel is stuck, and do not submit a timeout whose fee is higher than your free balance.

Ctrl-C once finishes the current session, then stops. If you force-quit mid-session, wait about 20 minutes and run `reclaim-channels.sh <CHANNEL_ID>` to timeout the expired channel.

It prints balance, pick, settled and vouchers lines on the console, and writes JSON to `./spender.log`.

**Do not run two spenders on one wallet.**

Testnet fees can spike hard. We saw timeout quotes around 8 to 22 FLOP, then later around 0.09 FLOP. If a timeout fee is higher than your free balance, do not submit.

## 3. Reclaim stuck channels

A channel that is still **Open** past `sla.maxDuration` (1200 blocks, about 20 minutes at ~1s block time on this testnet) is refunded with `computeChannel.timeout`, not `flop channel finalize`.

`finalize` is only for a force-settled channel after its challenge window. On an Open channel it fails with `BadState` and still burns the fee.

The timeout fee is taken from your **free** balance first, before escrow is returned. If the quote is higher than your free FLOP, do not submit. Re-run `--dry-run` later, after the multiplier drops.

Run the reclaim script by itself after a failed or force-quit session (for example to inspect status, or to refund a stuck channel). With no ids, it finds this keystore's own unfinished channels itself (it asks the testnet explorer for this wallet's channels, drops the ones already settled or refunded, then confirms each one on-chain):

```bash
# Mac (caffeinate keeps the Mac awake while it waits for expiry)
caffeinate -i bash reclaim-channels.sh

# Linux (no caffeinate)
bash reclaim-channels.sh
```

To inspect first, without submitting anything and without a password:

```bash
bash reclaim-channels.sh --dry-run
```

You can also pass explicit ids from `flop channel list` or the [testnet explorer](https://testnet.flopscan.io/). In docs and chat, refer to them as `<CHANNEL_ID>`:

```bash
bash reclaim-channels.sh --dry-run <CHANNEL_ID>
bash reclaim-channels.sh <CHANNEL_ID>
```

### Submit only if the fee fits

For each channel, the script:

1. Reads on-chain state for the channels it finds (or the ids you passed). If the explorer is down, auto-detect says so and asks you to pass the ids
2. Picks `timeout` (Open past maxDuration), `expireForceOpen` (PendingAck past the ack window), or `finalize` (force-settled, challenge window over)
3. Quotes the fee
4. Submits only if the channel belongs to this keystore, the call is eligible, and the fee is at or under the free balance
5. Refunds escrow to the same wallet. It will not transfer FLOP anywhere else

That is what unblocked the faucet for me. Two stuck Open channels returned 7.5 FLOP, which cleared the spend gate. The next claim loop then received a 10 FLOP grant.

## Reading the logs

- **Claim loop:** each attempt prints a timestamp, HTTP status and reason. Unusual replies are saved to `last-unusual-reply.json`. A grant prints `*** GRANT LANDED ***`.
- **Spender console:** human lines for balance, fees, pick, settled, vouchers, timeouts and waits.
- **`spender.log`:** one JSON object per line, same events, with no password and with ids shortened. Follow it with:

```bash
tail -f spender.log
```

Useful event names: `balance`, `pick`, `pick_skipped`, `session_ok`, `session_fail`, `waiting_for_faucet`.

- **`session-<date>-<n>.log`:** each session saves the full CLI output, which includes full channel ids, transaction hashes and miner addresses. These stay on your machine (`*.log` is gitignored). Delete them before sharing the folder or pasting logs anywhere.

## Troubleshooting

| Symptom | Likely cause | What to do |
| --- | --- | --- |
| `503 faucet_busy`, long claim loop | Faucet is overloaded; reply carries `retry_after` | Leave `claim-loop.sh` running. One run took about 64 tries |
| `429` | You claimed too fast | The loop already backs off. Do not start a second loop |
| `403 agent_spend_missing` | Refill needs at least 0.5 FLOP of finalized qualifying spend since the last grant | Stop the claim loop. Spend, or reclaim stuck Open channels first |
| `ip_cooldown` | This IP already received a grant | Wait 24 hours, then claim again |
| `flop channel finalize` fails with `BadState` and still burns a fee | Channel is still Open, not force-settled | Use `timeout`, not `finalize`. `bash reclaim-channels.sh --dry-run` |
| Timeout fee higher than free balance | Testnet fee multiplier spiked (we saw quotes around 8 to 22 FLOP) | Do not submit. Re-run `--dry-run` later, after the multiplier drops |
| `RUNTIME_INCOMPATIBLE` | SDK 0.15 against runtime spec 1014049 | Use SDK **0.16.0** (the scripts install it) |
| Spender says only N FLOP free, not enough for a session | Balance is below the ~1.2 FLOP stop level (1 FLOP escrow + fees + buffer) | Run `claim-loop.sh`. A running spender will pick the grant up |
| Session failed, channel left Open | Miner or RPC problem; miner goes on a 45-minute cooldown | Wait ~20 minutes, then run `reclaim-channels.sh <CHANNEL_ID>` |
| Session opens a channel, then nothing happens — no reply, no `settle_tx`, escrow stuck Open | No public endpoint was supplied; the CLI defaulted to the miner host's loopback `http://127.0.0.1:8645` | Do not re-run blind. Pick a ready miner first and pass `--endpoint <ENDPOINT> --miner <MINER> --via force` (see section 2). Reclaim the stuck channel after `maxDuration` |
| `session run` says the offer's venue is null / no endpoint | Signed offers from the mailbox indexer carry no public endpoint | Use the ready-miner pick in section 2 instead of the offer-only path |
| Two sessions fighting / unexpected locks | Two spenders on the same wallet | Run only one spender |
| Auto-detect finds nothing | Explorer flap, or the channel is not past maxDuration yet | Wait and retry, or pass an explicit `<CHANNEL_ID>` |
| Spender says `skipping pick: every pick needs at least N FLOP escrow` | The ready miners' `min_escrow_flop` is above your `--escrow`, and the free balance cannot cover it (or `FLOP_ALLOW_ESCROW_RAISE=0`) | Wait for a cheaper pick, claim a refill, or raise `--escrow` |
| `declare: -A: invalid option` from an older `spender.sh` | macOS ships bash 3.2, which has no associative arrays | Update to this version (1.2.1), which keeps the miner cooldown in a temp file |

## When you are done

Delete `wallet.json` from the machine you used to claim, farm or reclaim. Keep the recovery phrase offline, not in this folder. `spender.log` can also hold short channel prefixes, and `session-<date>-<n>.log` holds full ids and hashes; delete them if you do not want them sitting on disk.

## Windows

The scripts are bash, so they will not run in Command Prompt or PowerShell. On Windows, run everything inside WSL (Windows Subsystem for Linux), as if it were Linux. Once you are inside WSL, the steps are the same as the Mac and Linux guide above — only the setup and the `caffeinate` part are different.

### 1. Install WSL

In PowerShell, as administrator:

```powershell
wsl --install
```

Restart your computer when it asks, then open **Ubuntu** from the Start menu and finish setting up a username and password for it.

### 2. Install Node.js 18+ inside WSL

In the Ubuntu terminal:

```bash
curl -fsSL https://deb.nodesource.com/setup_20.x | sudo -E bash -
sudo apt install -y nodejs
node --version
```

### 3. Follow the Mac and Linux guide from inside WSL

Still in the Ubuntu terminal, run the same steps as above:

```bash
git clone https://github.com/0andadream/flop-testnet-faucet-guide
cd flop-testnet-faucet-guide
```

Copy your `wallet.json` into that folder, then:

```bash
bash claim-loop.sh
bash spender.sh --dry-run
bash spender.sh
bash reclaim-channels.sh
```

Notes for Windows:

- Do not use `caffeinate -i` — it is Mac-only. On Windows, just run `bash reclaim-channels.sh` (and the other scripts) on their own. Keep the laptop awake while a long claim or reclaim runs.
- The faucet locks the IP it sees. Claim, farm, and reclaim from the same WSL machine, so the faucet sees one IP.
- Keep `wallet.json` inside WSL, not in a Windows folder, and delete it from the machine when you are done. Keep your recovery phrase offline.

## License

MIT. See [LICENSE](./LICENSE).
