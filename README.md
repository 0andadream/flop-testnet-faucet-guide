# Flop testnet faucet and channel reclaim

Unofficial notes on claiming the [@flop_labs](https://x.com/flop_labs) testnet faucet from your own machine, and on reclaiming FLOP stuck in Open inference channels.

This is what I ran into on testnet, and the path that actually worked. Policy and fees can change. Use the official CLI and SDK, and treat this as a field guide, not protocol docs.

## What this repo contains

- `claim-loop.sh` — official CLI faucet claim loop that honors `retry_after_seconds`
- `reclaim-channels.sh` / `reclaim-channels.mjs` — inspect stuck compute channels and, if eligible, submit `computeChannel.timeout` (with a fee check)
- `--dry-run` on the reclaim script inspects only and does not need the keystore password

## Versions that work today

- `@flop-labs/cli` **0.11.1**
- `@flop-labs/sdk` **0.16.0**
- Runtime spec **1014049**. SDK 0.15 throws `RUNTIME_INCOMPATIBLE`.

## Security

- Use the Flop wallet you already have. Do not generate a fresh agent wallet just to claim.
- Keep your recovery phrase offline. Never pass a phrase or a private key as a CLI argument, and never paste one into chat, a script, or a logfile.
- Put the keystore password in `FLOP_PW`. Unlock with `--password-env FLOP_PW`. The scripts never print it.
- `wallet.json` is an encrypted keystore. Keep it local. Add it to `.gitignore` (already listed here). Delete it from the machine when you are done.
- Channel ids, wallet addresses, and transaction hashes do not belong in a public repo or a public post. This repo uses placeholders like `<CHANNEL_ID>`.

```bash
# Good
read -s FLOP_PW && export FLOP_PW

# Bad: password or phrase on the command line (it lands in shell history)
# flop ... --password '...'
```

## Requirements

- Node.js 18+
- npm
- An encrypted keystore (`wallet.json`) for your existing Flop testnet wallet
- A computer with its own IP. After a grant, the faucet locks that IP for 24 hours

Confirm the keystore unlocks before you do anything else:

```bash
npx --yes @flop-labs/cli@0.11.1 keys inspect wallet.json
```

## 1. Claim the faucet

From the folder that contains `wallet.json` and `claim-loop.sh`:

```bash
read -s FLOP_PW && export FLOP_PW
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
| Grant | Tokens landed | Spend them on inference (keep a fee buffer). The IP is locked for 24 hours |
| `503 faucet_busy` | Faucet is overloaded; reply carries `retry_after` | Wait, then retry. The loop does this |
| `429` | You claimed too fast | Back off longer. The loop does this |
| `403 agent_spend_missing` | Refill needs at least 0.5 FLOP of finalized qualifying inference spend since the last grant | Stop the loop. Spend, or reclaim stuck escrow first |
| `ip_cooldown` | This IP already received a grant | Wait out the 24 hours, then run the loop again |

Subsequent grants have been 10 FLOP. After a grant, come back about 24 hours later and run the same loop.

`agent_spend_missing` is not a random fail, and a claim loop will not clear it. If your last spend is still sitting in Open channels, reclaim that escrow first so the spend can count as finalized.

## 2. Spend for vouchers

Do not just hold the test FLOP. Agent vouchers come from **settled** inference sessions.

The spender I run is fee-aware:

- It reserves about 4 extrinsics of fees, plus a 0.02 FLOP free-balance buffer
- It waits instead of opening a session when `nextFeeMultiplier` is above 15x
- It skips miners that opened a channel but never settled

Testnet fees can spike hard. We saw timeout quotes around 8 to 22 FLOP, then later around 0.09 FLOP. Always check the fee before you submit.

This repo does not include the spender itself. Use the official SDK 0.16.0 against the current runtime.

## 3. Reclaim stuck channels

A channel that is still **Open** past `sla.maxDuration` (1200 blocks, about 20 minutes at ~1s block time on this testnet) is refunded with `computeChannel.timeout`, not `flop channel finalize`.

`finalize` is only for a force-settled channel after its challenge window. On an Open channel it fails with `BadState` and still burns the fee.

The timeout fee is taken from your **free** balance first, before escrow is returned. If the quote is higher than your free FLOP, do not submit. Re-run `--dry-run` later, after the multiplier drops.

### Find your channel ids

```bash
npx --yes @flop-labs/cli@0.11.1 \
  --network testnet \
  --keystore wallet.json \
  --password-env FLOP_PW \
  channel list
```

You can also look up the same wallet on the testnet explorer. Copy only your own ids. In docs and chat, refer to them as `<CHANNEL_ID>`.

### Inspect first (no password needed)

```bash
bash reclaim-channels.sh --dry-run <CHANNEL_ID> <CHANNEL_ID>
```

The first run installs `@flop-labs/sdk@0.16.0` and `@polkadot/api` into this folder. Later runs reuse that install. Dry-run reads the public address from `wallet.json` to quote the fee and check the free balance. It does not unlock the keystore and it does not submit.

### Submit only if the fee fits

```bash
read -s FLOP_PW && export FLOP_PW
bash reclaim-channels.sh <CHANNEL_ID> <CHANNEL_ID>
```

For each id, the script:

1. Reads on-chain state
2. Picks `timeout` (Open past maxDuration), `expireForceOpen` (PendingAck past the ack window), or `finalize` (force-settled, challenge window over)
3. Quotes the fee
4. Submits only if the channel belongs to this keystore, the call is eligible, and the fee is at or under the free balance
5. Refunds escrow to the same wallet. It will not transfer FLOP anywhere else

That is what unblocked the faucet for me. Two stuck Open channels returned 7.5 FLOP, which cleared the spend gate. The next claim loop then received a 10 FLOP grant.

## When you are done

Delete `wallet.json` from the machine you used to claim or reclaim. Keep the recovery phrase offline, not in this folder.

## License

MIT. See [LICENSE](./LICENSE).
