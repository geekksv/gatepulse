#!/usr/bin/env bash
# Usage: ./deploy/smoke-test.sh [base-url]      e.g. https://gp.duckdns.org   (default https://localhost)
# End-to-end checks against a running stack. Set INSECURE=1 for self-signed certificates.
# Used by CI (Compose stack on the runner) and by hand after a deploy.
set -euo pipefail
cd "$(dirname "$0")/.."
BASE="${1:-https://localhost}"
CURL=(curl -s -o /tmp/gp_body -w "%{http_code}")
[[ "${INSECURE:-0}" == "1" ]] && CURL+=(-k)
KEY="${WEBHOOK_SECRET:-$(cat secrets/webhook_secret)}"
FAILED=0

sign() { printf '%s' "$1" | openssl dgst -sha256 -hmac "$KEY" | awk '{print "sha256="$NF}'; }

check() {  # name expected actual
  if [[ "$2" == "$3" ]]; then echo "PASS  $1 -> $3"; else echo "FAIL  $1 -> got $3, want $2"; FAILED=1; fi
}

post() {  # body signature delivery-id
  "${CURL[@]}" -X POST "$BASE/v1/events" -H "Content-Type: application/json" \
    -H "X-Hub-Signature-256: $2" -H "X-GitHub-Delivery: $3" --data-binary "$1"
}

ID="smoke-$(date +%s)-$RANDOM"
BODY='{"action":"push","repo":"gatepulse"}'

check "GET /healthz"                 200 "$("${CURL[@]}" "$BASE/healthz")"
check "signed event (new)"           201 "$(post "$BODY" "$(sign "$BODY")" "$ID")"
check "same event again (duplicate)" 200 "$(post "$BODY" "$(sign "$BODY")" "$ID")"
grep -q '"duplicate":true' /tmp/gp_body && echo "PASS  body says duplicate:true" \
  || { echo "FAIL  body: $(cat /tmp/gp_body)"; FAILED=1; }
check "wrong signature"              401 "$(post "$BODY" "sha256=deadbeef" "$ID-x")"
check "invalid JSON (signed)"        400 "$(post "not-json" "$(sign "not-json")" "$ID-y")"

exit "$FAILED"
