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
# Models tried, in order, when the pick for MODEL needs a bigger escrow than ESCROW.
FALLBACK_MODELS="${FLOP_FALLBACK_MODELS-qwen/qwen3-4b}"
# Raise the session escrow to the pick's min_escrow_flop when no model fits ESCROW.
# Set FLOP_ALLOW_ESCROW_RAISE=0 to never go above ESCROW (skip and wait instead).
ALLOW_RAISE="${FLOP_ALLOW_ESCROW_RAISE:-1}"
# FLOP left free on top of the session escrow for network fees (open ~0.05-0.08).
FEE_MARGIN="${FLOP_FEE_MARGIN:-0.2}"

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
     (default 1.2), FLOP_PICK_URL, FLOP_RPC, FLOP_PROMPT,
     FLOP_FALLBACK_MODELS (default qwen/qwen3-4b; space-separated, empty to
     disable), FLOP_ALLOW_ESCROW_RAISE (default 1), FLOP_FEE_MARGIN (0.2).

Escrow: the directory pick reports min_escrow_flop, the smallest escrow that
miner serves right now. The session escrow is never below that minimum: if
the pick for --model needs more than --escrow, the spender tries the fallback
models at --escrow, then (if allowed) raises the escrow to that minimum when
the free balance covers it plus fees. Otherwise it waits for another pick.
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

# Pick a ready miner for one model. Prints: miner<TAB>endpoint<TAB>model<TAB>min_escrow_flop
fetch_pick() { # fetch_pick <model>
  curl -fsS --max-time 20 "$PICK_URL?model=$1&flop=$ESCROW" 2>/dev/null | python3 -c '
import sys, json
try:
    d = json.load(sys.stdin)
except Exception:
    sys.exit(1)
miner, endpoint, model = d.get("miner"), d.get("endpoint"), d.get("model")
if not (miner and endpoint and model):
    sys.exit(1)
mn = d.get("min_escrow_flop")
try:
    mn = float(mn) if mn is not None else 0.0
except (TypeError, ValueError):
    mn = 0.0
print("\t".join([str(miner), str(endpoint), str(model), repr(mn)]))
'
}

num_le() { python3 -c "import sys; sys.exit(0 if float(sys.argv[1]) <= float(sys.argv[2]) + 1e-9 else 1)" "$1" "$2" 2>/dev/null; }
num_ge() { python3 -c "import sys; sys.exit(0 if float(sys.argv[1]) + 1e-9 >= float(sys.argv[2]) else 1)" "$1" "$2" 2>/dev/null; }
num_add() { python3 -c "import sys; print(round(float(sys.argv[1]) + float(sys.argv[2]), 6))" "$1" "$2"; }
num_max() { python3 -c "import sys; a=float(sys.argv[1]); b=float(sys.argv[2]); print(sys.argv[1] if a >= b else sys.argv[2])" "$1" "$2"; }

# Choose a pick and the session escrow. Sets PICK_MINER PICK_ENDPOINT PICK_MODEL
# PICK_MIN_ESCROW SESSION_ESCROW PICK_NOTE. Returns 1 if the directory gave no
# pick, 2 if every pick needs more escrow than we can or may use.
#   1. preferred model, if its min_escrow_flop <= ESCROW  -> escrow ESCROW
#   2. fallback models, same test                        -> escrow ESCROW
#   3. raise escrow to the smallest min_escrow_flop seen, if allowed and
#      free >= that + FEE_MARGIN
choose_pick() {
  local free="${1:-0}" m line miner endpoint model mn
  local raise_line="" raise_min=""
  PICK_MINER=""; PICK_ENDPOINT=""; PICK_MODEL=""; PICK_MIN_ESCROW=""; SESSION_ESCROW=""; PICK_NOTE=""
  local any=0
  for m in $MODEL $FALLBACK_MODELS; do
    line=$(fetch_pick "$m") || continue
    any=1
    miner=$(printf '%s' "$line" | cut -f1)
    endpoint=$(printf '%s' "$line" | cut -f2)
    model=$(printf '%s' "$line" | cut -f3)
    mn=$(printf '%s' "$line" | cut -f4)
    if num_le "$mn" "$ESCROW"; then
      PICK_MINER="$miner"; PICK_ENDPOINT="$endpoint"; PICK_MODEL="$model"; PICK_MIN_ESCROW="$mn"
      SESSION_ESCROW="$ESCROW"
      [ "$m" != "$MODEL" ] && PICK_NOTE="fallback model: $MODEL pick needs more than $ESCROW FLOP escrow"
      return 0
    fi
    if [ -z "$raise_min" ] || num_le "$mn" "$raise_min"; then
      raise_min="$mn"; raise_line="$line"
    fi
  done
  [ "$any" -eq 1 ] || return 1
  if [ "$ALLOW_RAISE" = "1" ] && num_ge "$free" "$(num_add "$raise_min" "$FEE_MARGIN")"; then
    PICK_MINER=$(printf '%s' "$raise_line" | cut -f1)
    PICK_ENDPOINT=$(printf '%s' "$raise_line" | cut -f2)
    PICK_MODEL=$(printf '%s' "$raise_line" | cut -f3)
    PICK_MIN_ESCROW="$raise_min"
    SESSION_ESCROW="$raise_min"
    PICK_NOTE="escrow raised from $ESCROW to $raise_min FLOP (the pick's min_escrow_flop)"
    return 0
  fi
  PICK_MIN_ESCROW="$raise_min"
  if [ "$ALLOW_RAISE" = "1" ]; then
    PICK_NOTE="every pick needs at least $raise_min FLOP escrow, and free $free FLOP does not cover $raise_min + $FEE_MARGIN fees"
  else
    PICK_NOTE="every pick needs at least $raise_min FLOP escrow, above --escrow $ESCROW (FLOP_ALLOW_ESCROW_RAISE=0)"
  fi
  return 2
}

# Portable timeout: GNU timeout, gtimeout (Homebrew coreutils), or python3.
run_with_timeout() {
  local secs="$1"; shift
  if command -v timeout >/dev/null 2>&1; then
    timeout "$secs" "$@"
  elif command -v gtimeout >/dev/null 2>&1; then
    gtimeout "$secs" "$@"
  else
    python3 -c '
import subprocess, sys
try:
    rc = subprocess.call(sys.argv[2:], timeout=float(sys.argv[1]))
except subprocess.TimeoutExpired:
    rc = 124
except OSError as e:
    sys.stderr.write("could not start %s: %s\n" % (sys.argv[2], e))
    rc = 127
sys.exit(rc)
' "$secs" "$@"
  fi
}

# Per-miner cooldown, kept in a temp file (miner<TAB>unix_time) so this works
# on macOS bash 3.2, which has no associative arrays.
COOLDOWN_FILE=""
cooldown_init() {
  COOLDOWN_FILE=$(mktemp "${TMPDIR:-/tmp}/flop-spender-cooldown.XXXXXX") || COOLDOWN_FILE=""
}
cooldown_cleanup() { [ -n "$COOLDOWN_FILE" ] && rm -f "$COOLDOWN_FILE"; }
cooldown_mark() { [ -n "$COOLDOWN_FILE" ] && printf '%s\t%s\n' "$1" "$(date +%s)" >> "$COOLDOWN_FILE"; }
cooldown_last() {
  [ -n "$COOLDOWN_FILE" ] || { echo 0; return; }
  awk -F '\t' -v m="$1" '$1 == m { t = $2 } END { print t + 0 }' "$COOLDOWN_FILE"
}

# --- dry run ---------------------------------------------------------------
FREE=$(balance_free)
VOUCH=$(vouchers)
echo "wallet: $ADDRESS"
echo "free: ${FREE:-unknown} FLOP   agent vouchers: ${VOUCH:-unknown}"
echo "model: $MODEL   escrow/session: $ESCROW FLOP   stop below: $MIN_FREE FLOP free"
choose_pick "${FREE:-0}"; pick_rc=$?
if [ "$pick_rc" -eq 0 ]; then
  echo "ready miner pick: $PICK_MINER  $PICK_MODEL  $PICK_ENDPOINT"
  echo "pick min escrow: $PICK_MIN_ESCROW FLOP   session escrow that would be used: $SESSION_ESCROW FLOP"
  [ -n "$PICK_NOTE" ] && echo "note: $PICK_NOTE"
elif [ "$pick_rc" -eq 2 ]; then
  echo "ready miner pick: skipped. $PICK_NOTE"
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
cooldown_init
trap cooldown_cleanup EXIT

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
  choose_pick "$FREE"; pick_rc=$?
  if [ "$pick_rc" -eq 1 ]; then
    echo "no ready miner from the directory, waiting 60s"
    sleep 60
    continue
  elif [ "$pick_rc" -eq 2 ]; then
    echo "skipping pick: $PICK_NOTE. Waiting 60s"
    log_json pick_skipped "min_escrow:$PICK_MIN_ESCROW" "free:$FREE"
    sleep 60
    continue
  fi
  now=$(date +%s)
  failed_at=$(cooldown_last "$PICK_MINER")
  if [ $((now - failed_at)) -lt 2700 ] && [ "$failed_at" -ne 0 ]; then
    echo "miner $PICK_MINER failed recently, waiting 60s for another pick"
    sleep 60
    continue
  fi

  n=$((n + 1))
  echo "=== session $n  miner $PICK_MINER  $PICK_MODEL  $PICK_ENDPOINT  escrow $SESSION_ESCROW FLOP ==="
  [ -n "$PICK_NOTE" ] && echo "note: $PICK_NOTE"
  log_json pick "miner:$PICK_MINER" "model:$PICK_MODEL" "endpoint:$PICK_ENDPOINT" "escrow:$SESSION_ESCROW" "min_escrow:$PICK_MIN_ESCROW"
  out=$(run_with_timeout "$SESSION_TIMEOUT" $FLOP_CLI --network testnet \
    --rpc "$RPC" --rpc-timeout 60000 \
    --keystore "$KEYSTORE" --password-env FLOP_PW session run \
    --via force --miner "$PICK_MINER" --endpoint "$PICK_ENDPOINT" \
    --model "$PICK_MODEL" --max-flop "$SESSION_ESCROW" --max-duration 1200 \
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
    cooldown_mark "$PICK_MINER"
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
