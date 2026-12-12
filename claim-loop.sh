#!/usr/bin/env bash
# Async Flop testnet faucet claim from this machine's own IP.
#
# One signed claim with "async": true, then poll the faucet receipt
# until it lands, fails, or hits cooldown. Timeout / lost reply
# resends the SAME nonce — it never pays twice. This replaces the old
# sync loop that sent fresh attempts for hours on 503 faucet_busy.
#
# Refill scales now: floor 10 FLOP, 2x inference spend, rolling 24h
# cap 1000, min spend 0.425. Spend first if you want more than 10.
#
# Usage:
#   read -s FLOP_PW && export FLOP_PW
#   bash claim-loop.sh              # async claim, then poll
#   bash claim-loop.sh --dry-run    # check + sign, submit nothing
#   bash claim-loop.sh --nonce <n>  # reconcile a previous claim
#
# Password is read from env FLOP_PW only, never passed as an argument
# and never printed.
set -u

DIR="$(cd "$(dirname "$0")" && pwd)"
cd "$DIR"

KEYSTORE="${FLOP_KEYSTORE:-wallet.json}"

if [ -z "${FLOP_PW:-}" ]; then
  echo "Set the keystore password first (it will not be echoed):"
  echo "  read -s FLOP_PW && export FLOP_PW"
  echo "Then run: bash claim-loop.sh"
  exit 1
fi

if [ ! -f "$KEYSTORE" ]; then
  echo "missing keystore: $KEYSTORE"
  exit 1
fi

if [ ! -d node_modules/@polkadot/keyring ]; then
  echo "Installing dependencies (first run only)…"
  npm install --no-audit --no-fund
fi

exec node claim-async.mjs "$@"
