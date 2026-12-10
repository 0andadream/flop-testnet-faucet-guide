#!/usr/bin/env bash
# Loop the official Flop CLI faucet claim from this machine's own IP.
# Honors retry_after_seconds on 503 faucet_busy and 429 rate limits.
# Password is read from env FLOP_PW only, never passed as a CLI argument.
set -u

DIR="$(cd "$(dirname "$0")" && pwd)"
cd "$DIR"

FLOP_CLI="${FLOP_CLI:-npx --yes @flop-labs/cli@0.11.1}"
KEYSTORE="${FLOP_KEYSTORE:-wallet.json}"
MAX_ATTEMPTS="${FLOP_CLAIM_MAX_ATTEMPTS:-2000}"
MIN_BUSY_WAIT="${FLOP_CLAIM_MIN_WAIT:-30}"

if [ -z "${FLOP_PW:-}" ]; then
  if [ -t 0 ]; then
    printf 'keystore password (hidden): ' >&2
    IFS= read -r -s FLOP_PW
    echo >&2
    export FLOP_PW
  else
    echo "Set the keystore password first (it will not be echoed):"
    echo "  read -s FLOP_PW && export FLOP_PW"
    echo "Then run: bash claim-loop.sh"
    exit 1
  fi
fi
if [ -z "${FLOP_PW:-}" ]; then
  echo "empty password, stopping"
  exit 1
fi

if [ ! -f "$KEYSTORE" ]; then
  echo "missing keystore: $KEYSTORE"
  exit 1
fi

echo "Claim loop starting. CLI: $FLOP_CLI"
echo "Keystore: $KEYSTORE  (password from FLOP_PW, not printed)"
echo "Honors retry_after_seconds. Stop conditions: grant, ip_cooldown, agent_spend_missing, bad password."
echo

for i in $(seq 1 "$MAX_ATTEMPTS"); do
  out=$($FLOP_CLI --network testnet --keystore "$KEYSTORE" --password-env FLOP_PW faucet request --json 2>&1)
  rc=$?
  st=$(printf '%s' "$out" | grep -o '"status": *[0-9]*' | head -1)
  rs=$(printf '%s' "$out" | grep -o '"reason": *"[^"]*"' | head -1)
  echo "[$(date '+%H:%M:%S')] attempt $i $st $rs"

  case "$st" in
    *503*|*429*|"") ;;
    *) printf '%s\n' "$out" > last-unusual-reply.json ;;
  esac

  if [ "$rc" -eq 0 ]; then
    echo "*** GRANT LANDED ***"
    exit 0
  fi

  case "$out" in
    *ip_cooldown*|*agent_spend_missing*|*spend_required*|*"wrong password"*|*"Unable to decode"*)
      echo "----- full faucet reply -----"
      echo "$out"
      echo "STOP: see message above"
      exit 1
      ;;
  esac

  ra=$(printf '%s' "$out" | grep -o '"retry_after_seconds": *[0-9]*' | grep -o '[0-9]*$' | head -1)
  [ -z "$ra" ] && ra="$MIN_BUSY_WAIT"

  if printf '%s' "$out" | grep -q '"status": *429'; then
    wait=$((ra + 15))
    echo "rate limited, waiting ${wait}s"
  else
    [ "$ra" -lt "$MIN_BUSY_WAIT" ] && ra="$MIN_BUSY_WAIT"
    wait=$((ra + RANDOM % 10))
    echo "faucet busy, waiting ${wait}s"
  fi
  sleep "$wait"
done

echo "STOP: $MAX_ATTEMPTS attempts, no grant"
exit 1
