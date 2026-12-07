#!/usr/bin/env bash
# Reclaim escrow from stuck Flop testnet compute channels back to the same wallet.
# See reclaim-channels.mjs for why this uses computeChannel.timeout rather than
# `flop channel finalize`.
#
# Password is only read inside the script from env FLOP_PW, never passed as an argv flag.
set -euo pipefail
DIR="$(cd "$(dirname "$0")" && pwd)"
cd "$DIR"

usage() {
  cat <<'EOF'
Usage: bash reclaim-channels.sh [--dry-run|--status] <CHANNEL_ID> [<CHANNEL_ID> ...]

Prints on-chain status and expiry for each channel id, then (unless --dry-run)
submits the matching computeChannel call for each one that is eligible,
refunding escrow to the same wallet.

  --dry-run / --status   inspect only; no keystore password needed
  live run               requires FLOP_PW and wallet.json in this folder

Do not use: flop channel finalize  (wrong state for an Open channel, burns the fee).

Channel ids are 0x-prefixed 32-byte ids from `flop channel list` or the explorer.
Use placeholders in docs and chat. Do not paste other people's ids.
EOF
}

if [ "$#" -eq 0 ]; then
  usage
  exit 1
fi

DRY=0
IDS=()
for arg in "$@"; do
  case "$arg" in
    --dry-run|--status|-n) DRY=1 ;;
    --help|-h)
      usage
      exit 0
      ;;
    -*)
      echo "unknown option: $arg"
      usage
      exit 1
      ;;
    *)
      IDS+=("$arg")
      ;;
  esac
done

if [ "${#IDS[@]}" -eq 0 ]; then
  echo "pass at least one <CHANNEL_ID>"
  usage
  exit 1
fi

if [ "$DRY" -eq 0 ]; then
  if [ -z "${FLOP_PW:-}" ]; then
    echo "Set the keystore password first (it will not be echoed):"
    echo "  read -s FLOP_PW && export FLOP_PW"
    echo "Then run: bash reclaim-channels.sh <CHANNEL_ID> [<CHANNEL_ID> ...]"
    exit 1
  fi
  if [ ! -f "${FLOP_KEYSTORE:-wallet.json}" ]; then
    echo "missing ${FLOP_KEYSTORE:-wallet.json}"
    exit 1
  fi
else
  if [ ! -f "${FLOP_KEYSTORE:-wallet.json}" ]; then
    echo "missing ${FLOP_KEYSTORE:-wallet.json} (needed to read the public address for a fee quote)"
    exit 1
  fi
fi

export FLOP_RPC_TIMEOUT_MS="${FLOP_RPC_TIMEOUT_MS:-120000}"
export FLOP_KEYSTORE="${FLOP_KEYSTORE:-$DIR/wallet.json}"

# Official SDK 0.16.0, same release train as @flop-labs/cli@0.11.1.
# Runtime spec 1014049 rejects SDK 0.15 with RUNTIME_INCOMPATIBLE.
if [ ! -f package.json ]; then
  printf '%s\n' '{ "name": "flop-testnet-faucet-reclaim", "private": true, "version": "1.0.0", "type": "module" }' > package.json
fi
if [ ! -d node_modules/@flop-labs/sdk ] || [ ! -d node_modules/@polkadot/api ] \
  || [ ! -d node_modules/@polkadot/keyring ] || [ ! -d node_modules/@polkadot/util ] \
  || [ ! -d node_modules/@polkadot/util-crypto ]; then
  echo "First run: installing @flop-labs/sdk@0.16.0 and @polkadot/api@17.0.2 into this folder..."
  npm install --no-save --no-fund --no-audit \
    @flop-labs/sdk@0.16.0 \
    @polkadot/api@17.0.2 \
    @polkadot/keyring@14.0.3 \
    @polkadot/util@14.0.3 \
    @polkadot/util-crypto@14.0.3
fi

exec node "$DIR/reclaim-channels.mjs" "$@"
