#!/usr/bin/env bash
# Usage: ./deploy/send.sh [url] [delivery-id]
set -euo pipefail
URL="${1:-http://localhost/v1/events}"
ID="${2:-$(cat /proc/sys/kernel/random/uuid)}"
BODY='{"action":"push","repo":"gatepulse"}'
KEY="$(cat secrets/webhook_secret)"
SIG="sha256=$(printf '%s' "$BODY" | openssl dgst -sha256 -hmac "$KEY" | awk '{print $NF}')"

curl -s -w " HTTP %{http_code}\n" -X POST "$URL" \
  -H "Content-Type: application/json" \
  -H "X-Hub-Signature-256: $SIG" \
  -H "X-GitHub-Delivery: $ID" \
  -d "$BODY"
