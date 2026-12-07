#!/usr/bin/env bash
# Farm Flop testnet inference for agent vouchers, one settled session at a time.
#
# Working method, verified 7 Dec 2026 (7 settled sessions in a row,
# agent vouchers 18.35 -> 25.35, 1 FLOP escrow each):
#   1. Pick a READY miner from the miner directory, fresh before every
#      session. The pick returns the miner account, its public HTTPS
#      endpoint, and the model.
#   2. Run one session against that miner and endpoint with --via force.
#   3. Stop when free balance drops below FLOP_MIN_FREE (default 1.2 FLOP).
#
# Do NOT open a session without an endpoint. The CLI defaults to the miner
# host's loopback (http://127.0.0.1:8645), so no miner can reply: the
# channel opens, escrow gets stuck Open, and nothing settles. That is what
# happened twice before this pick flow was used. The offer-only path
# (--via offer, no endpoint) has the same problem: signed offers from the
# official mailbox indexer carry venue: null, so there is no public
# endpoint to run against.
#
# A settled session prints a reply, a channel, a settle_tx,
# "cooperative": true and "verified_turns": 1. No reply and no settle_tx
# means it did not settle: do not count it as a voucher, and reclaim its
# channel once it expires (bash reclaim-channels.sh <CHANNEL_ID>).
#
# Password is read from env FLOP_PW only (or typed hidden at the prompt),
# never passed as a CLI argument and never printed or logged.
# Run ONE spender on a wallet at a time. Two processes race on the escrow.
set -u

DIR="$(cd "$(dirname "$0")" && pwd)"
cd "$DIR"

FLOP_CLI="${FLOP_CLI:-npx --yes @flop-labs/cli@0.11.1}"
KEYSTORE="${FLOP_KEYSTORE:-wallet.json}"
MODEL="${FLOP_MODEL:-qwen/qwen3-8b}"
ESCROW="${FLOP_ESCROW:-1}"
MIN_FREE="${FLOP_MIN_FREE:-1.2}"
MAX_SESSIONS="${FLOP_MAX_SESSIONS:-0}"   # 0 = run until free balance < MIN_FREE
PICK_URL="${FLOP_PICK_URL:-https://live.138-201-203-184.sslip.io/pick}"
RPC="${FLOP_RPC:-wss://38-9-98-155.sslip.io}"
PROMPT="${FLOP_PROMPT:-Reply with the word OK and nothing else.}"
LOOKUP_URL="${FLOP_LOOKUP_URL:-https://live.138-201-203-184.sslip.io/api/lookup}"
SESSION_TIMEOUT="${FLOP_SESSION_TIMEOUT:-300}"

DRY=0
while [ "$#" -gt 0 ]; do
  case "$1" in
    --dry-run|-n) DRY=1; shift ;;
    --help|-h)
      cat <<'EOF'
Usage: bash spender.sh [--dry-run] [--max-sessions N] [--model MODEL] [--escrow FLOP]

  --dry-run        show free balance, vouchers and the ready miner pick; no
                   password needed, nothing submitted
  --max-sessions N stop after N sessions (default: run until balance is low)
  --model MODEL    model slug, default qwen/qwen3-8b
  --escrow FLOP    escrow per session in FLOP, default 1

Env: FLOP_PW (keystore password, or type it hidden at the prompt),
     FLOP_KEYSTORE (default wallet.json), FLOP_ADDRESS (wallet address;
     auto-detected from the keystore when possible), FLOP_MIN_FREE
     (default 1.2), FLOP_PICK_URL, FLOP_RPC, FLOP_PROMPT.
EOF
      exit 0
      ;;
    --max-sessions) MAX_SESSIONS="$2"; shift 2 ;;
    --model) MODEL="$2"; shift 2 ;;
    --escrow) ESCROW="$2"; shift 2 ;;
    *) echo "unknown option: $1"; exit 1 ;;
  esac
done

command -v curl >/dev/null || { echo "curl is required"; exit 1; }
command -v python3 >/dev/null || { echo "python3 is required"; exit 1; }
[ -f "$KEYSTORE" ] || { echo "missing keystore: $KEYSTORE"; exit 1; }

ADDRESS="${FLOP_ADDRESS:-}"
if [ -z "$ADDRESS" ]; then
  ADDRESS=$($FLOP_CLI --network testnet keys inspect "$KEYSTORE" 2>/dev/null \
    | grep -oE '5[A-Za-z0-9]{40,}' | head -1)
fi
if [ -z "$ADDRESS" ]; then
  echo "could not detect the wallet address from $KEYSTORE"
  echo "set it explicitly: FLOP_ADDRESS=5... bash spender.sh --dry-run"
  exit 1
fi

# --- helpers ---------------------------------------------------------------
log_json() { # log_json <event> <key=value>...
  local event="$1"; shift
  local kv="" p
  for p in "$@"; do kv="$kv,\"$p\""; done
  printf '{"ts":"%s","event":"%s"%s}\n' "$(date -u +%FT%TZ)" "$event" "$kv" >> spender.log
}

balance_free() {
  $FLOP_CLI --network testnet --rpc-timeout 60000 balance "$ADDRESS" --json 2>/dev/null \
    | python3 -c "import sys,json; print(int(json.load(sys.stdin)['free'])/1e18)" 2>/dev/null
}

vouchers() {
  curl -fsS --max-time 15 "$LOOKUP_URL?address=$ADDRESS" 2>/dev/null \
    | python3 -c "import sys,json; print(json.load(sys.stdin)['vouchers']['agent'])" 2>/dev/null
}

pick_miner() { # sets PICK_MINER PICK_ENDPOINT PICK_MODEL
  local pick
  pick=$(curl -fsS --max-time 20 "$PICK_URL?model=$MODEL&flop=$ESCROW" 2>/dev/null) || return 1
  PICK_MINER=$(printf '%s' "$pick" | python3 -c "import sys,json; print(json.load(sys.stdin)['miner'])" 2>/dev/null)
  PICK_ENDPOINT=$(printf '%s' "$pick" | python3 -c "import sys,json; print(json.load(sys.stdin)['endpoint'])" 2>/dev/null)
  PICK_MODEL=$(printf '%s' "$pick" | python3 -c "import sys,json; print(json.load(sys.stdin)['model'])" 2>/dev/null)
  [ -n "$PICK_MINER" ] && [ -n "$PICK_ENDPOINT" ] && [ -n "$PICK_MODEL" ]
}

# --- dry run ---------------------------------------------------------------
FREE=$(balance_free)
VOUCH=$(vouchers)
echo "wallet: $ADDRESS"
echo "free: ${FREE:-unknown} FLOP   agent vouchers: ${VOUCH:-unknown}"
echo "model: $MODEL   escrow/session: $ESCROW FLOP   stop below: $MIN_FREE FLOP free"
if pick_miner; then
  echo "ready miner pick: $PICK_MINER  $PICK_MODEL  $PICK_ENDPOINT"
else
  echo "ready miner pick: FAILED (directory unreachable or no ready miner)"
fi
if [ "$DRY" -eq 1 ]; then
  echo "dry run only — nothing submitted, no password needed."
  exit 0
fi

# --- live run --------------------------------------------------------------
if [ -z "${FLOP_PW:-}" ]; then
  if [ -t 0 ]; then
    printf 'keystore password (hidden): '
    read -r -s FLOP_PW
    echo
    export FLOP_PW
  else
    echo "Set the keystore password first (it will not be echoed):"
    echo "  read -s FLOP_PW && export FLOP_PW"
    exit 1
  fi
fi

STOP=0
trap 'STOP=1; echo; echo "Ctrl-C: finishing the current session, then stopping."' INT
declare -A FAILED_MINER_AT=()

echo "Spender starting. Ctrl-C once finishes the current session, then stops."
echo "Logs: spender.log (JSON, no password, channel ids shortened)"

n=0
while [ "$STOP" -eq 0 ]; do
  if [ "$MAX_SESSIONS" -gt 0 ] && [ "$n" -ge "$MAX_SESSIONS" ]; then
    echo "reached --max-sessions $MAX_SESSIONS, stopping."
    break
  fi
  FREE=$(balance_free)
  if [ -z "$FREE" ]; then echo "could not read balance, waiting 60s"; sleep 60; continue; fi
  if ! python3 -c "import sys; sys.exit(0 if float('$FREE') >= float('$MIN_FREE') else 1)" 2>/dev/null; then
    echo "free balance $FREE FLOP is below $MIN_FREE FLOP, stopping. Run claim-loop.sh to refill."
    log_json waiting_for_faucet "free:$FREE"
    break
  fi
  if ! pick_miner; then
    echo "no ready miner from the directory, waiting 60s"
    sleep 60
    continue
  fi
  now=$(date +%s)
  failed_at="${FAILED_MINER_AT[$PICK_MINER]:-0}"
  if [ $((now - failed_at)) -lt 2700 ] && [ "$failed_at" -ne 0 ]; then
    echo "miner $PICK_MINER failed recently, waiting 60s for another pick"
    sleep 60
    continue
  fi

  n=$((n + 1))
  echo "=== session $n  miner $PICK_MINER  $PICK_MODEL  $PICK_ENDPOINT ==="
  log_json pick "miner:$PICK_MINER" "model:$PICK_MODEL" "endpoint:$PICK_ENDPOINT"
  out=$(timeout "$SESSION_TIMEOUT" $FLOP_CLI --network testnet \
    --rpc "$RPC" --rpc-timeout 60000 \
    --keystore "$KEYSTORE" --password-env FLOP_PW session run \
    --via force --miner "$PICK_MINER" --endpoint "$PICK_ENDPOINT" \
    --model "$PICK_MODEL" --max-flop "$ESCROW" --max-duration 1200 \
    --max-tokens 32 --prompt "$PROMPT" --json 2>&1)
  printf '%s\n' "$out" | tee "session-$(date +%Y-%m-%d)-$n.log" >/dev/null
  settle=$(printf '%s' "$out" | python3 -c "import sys,json; print(json.load(sys.stdin).get('settle_tx',''))" 2>/dev/null)
  channel=$(printf '%s' "$out" | python3 -c "import sys,json; print(json.load(sys.stdin).get('channel',''))" 2>/dev/null)
  if [ -n "$settle" ]; then
    echo "settled: $settle"
    log_json session_ok "miner:$PICK_MINER" "settle:${settle:0:10}...${settle: -4}" "channel:${channel:0:8}...${channel: -4}"
  else
    echo "session $n did NOT settle (no settle_tx). Miner on 45-min cooldown."
    echo "$out" | head -5
    FAILED_MINER_AT[$PICK_MINER]=$(date +%s)
    log_json session_fail "miner:$PICK_MINER" "channel:${channel:0:8}...${channel: -4}"
    if [ -n "$channel" ]; then
      echo "If this channel stays Open past maxDuration (~20 min), reclaim it:"
      echo "  bash reclaim-channels.sh $channel"
    fi
  fi
  FREE=$(balance_free)
  VOUCH=$(vouchers)
  echo "session $n done, free: ${FREE:-unknown} FLOP   agent vouchers: ${VOUCH:-unknown}"
  log_json balance "free:${FREE:-unknown}" "vouchers:${VOUCH:-unknown}"
  sleep 30
done

FREE=$(balance_free); VOUCH=$(vouchers)
echo "Spender stopped. free: ${FREE:-unknown} FLOP   agent vouchers: ${VOUCH:-unknown}"
