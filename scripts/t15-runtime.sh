#!/usr/bin/env bash
# Compares the Zone contracts each network runs with the T15 runtime pins the E2E lanes test
# (localnet/fixtures/t15-runtime.json). A network that is not on T15 is reported and skipped.
# Usage: scripts/t15-runtime.sh [moderato|mainnet]...   (default: both)
# Exits 1 when a runtime differs from its pin, and 2 when none differed but a network could not be read.
set -euo pipefail
cd "$(dirname "$0")/.."
pins=localnet/fixtures/t15-runtime.json

rpc_url() {
  case "$1" in
    moderato) echo https://rpc.moderato.tempo.xyz ;;
    mainnet) echo https://rpc.tempo.xyz ;;
    *) return 1 ;;
  esac
}

# An RPC error response has no result, so it fails like an unreachable endpoint.
rpc() {
  curl -sS --fail --retry 3 --max-time 30 "$1" -H 'content-type: application/json' \
    -d "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"$2\",\"params\":$3}" | jq -ce '.result'
}

# Fails on anything but hex, so a malformed answer is never compared.
code_sha256() {
  python3 -c 'import hashlib, sys; print(hashlib.sha256(bytes.fromhex(sys.argv[1].removeprefix("0x"))).hexdigest())' "$1"
}

unreadable() {
  echo "::error::Could not read $1 from $2, so its T15 pins are not fully checked. This is an RPC failure, not a mismatch; rerun once the RPC answers"
}

# Returns 1 on a mismatch and 2 when the RPC gives no answer.
compare() {
  local name=$1 url=$2 active contract key address pinned code live result=0
  active=$(rpc "$url" tempo_forkSchedule '[]' | jq -re '.active') || {
    unreadable "$name's fork schedule" "$url"
    return 2
  }
  # Only a fork name proves the chain is elsewhere. Anything else is an answer it cannot read.
  if [[ ! "$active" =~ ^T[0-9]+$ ]]; then
    unreadable "$name's fork schedule" "$url"
    return 2
  fi
  # Later forks replace the Portal again, so only a chain on T15 itself is comparable.
  if [[ "$active" != T15 ]]; then
    echo "::notice::$name runs $active, not T15; nothing to compare"
    return 0
  fi
  for contract in Portal=0x5AD1 Messenger=0x5A4d Verifier=0x5A56; do
    key=${contract%%=*} address="${contract#*=}$(printf '0%.0s' {1..36})"
    pinned=$(jq -re --arg key "$key" '.sha256[$key]' "$pins") || {
      echo "::error file=$pins::No sha256 pin for $key"
      return 1
    }
    if ! code=$(rpc "$url" eth_getCode "[\"$address\",\"latest\"]" | jq -re .) || ! live=$(code_sha256 "$code"); then
      unreadable "$name's $key" "$url"
      # A mismatch already found outranks the failed read.
      return $((result == 1 ? 1 : 2))
    fi
    if [[ "$live" == "$pinned" ]]; then
      echo "$name $key matches $pinned"
    else
      echo "::error file=$pins::$name runs $key $live, not the pinned $pinned; re-pin both T15 images and rerun the T15 E2E lanes"
      result=1
    fi
  done
  return "$result"
}

(($# > 0)) || set -- moderato mainnet
status=0
for network in "$@"; do
  url=$(rpc_url "$network") || {
    echo "Unknown network: $network" >&2
    exit 64
  }
  result=0
  compare "$network" "$url" || result=$?
  if ((result == 1 || status == 0)); then status=$result; fi
done
exit "$status"
