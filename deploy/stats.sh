#!/usr/bin/env bash
# Usage: ./deploy/stats.sh <test>        Measure REAL numbers for the README (Docker Compose mode).
#   image            image size of the running API vs a naive single-stage build
#   baseline         60 s k6 load test: throughput, p50/p95 latency, error rate
#   deploy <tag>     k6 runs WHILE deploy.sh rolls out <tag> -> failed requests during a deploy
#   kill             k6 runs while one API replica is killed -> success rate during a crash
#   restore          backup + DROP TABLE + restore drill -> rows and restore time
# Every result is printed and appended to docs/RESULTS.md as a ready-to-paste Markdown row.
set -euo pipefail
cd "$(dirname "$0")/.."
command -v k6 >/dev/null || { echo "Install k6 first: sudo snap install k6"; exit 1; }

DOMAIN="$(grep '^DOMAIN=' .env | cut -d= -f2)"
URL="https://${DOMAIN}/healthz"
INSECURE=0; curl -fsS -o /dev/null --max-time 5 "$URL" || INSECURE=1
mkdir -p docs
[[ -f docs/RESULTS.md ]] || printf '| Date | Test | Result |\n|---|---|---|\n' > docs/RESULTS.md
row() { echo "| $(date +%F) | $1 | $2 |" | tee -a docs/RESULTS.md; }

k6run() {  # duration -> sets TOTAL FAILED RPS P50 P95
  k6 run -q -e URL="$URL" -e INSECURE="$INSECURE" -e DURATION="$1" -e SUMMARY=/tmp/k6.json \
    deploy/load.js >/tmp/k6.txt 2>&1 || true   # thresholds may "fail"; we still want the numbers
  read -r TOTAL FAILED RPS P50 P95 < <(python3 -c "import json;d=json.load(open('/tmp/k6.json'));\
print(d['total'],d['failed'],round(d['rps'],1),round(d['p50'],1),round(d['p95'],1))")
}
pct() { python3 -c "print(f'{100*($1-$2)/$1:.2f}')"; }

case "${1:-}" in
  image)
    RUN=$(docker image inspect "$(docker compose ps --format '{{.Image}}' api | head -1)" -f '{{.Size}}')
    printf 'FROM python:3.12\nWORKDIR /app\nCOPY app/ .\nRUN pip install -r requirements.txt\nCMD ["python","main.py"]\n' \
      > /tmp/Dockerfile.naive
    docker build -q -f /tmp/Dockerfile.naive -t gatepulse:naive . >/dev/null
    NAIVE=$(docker image inspect gatepulse:naive -f '{{.Size}}')
    row "Image size" "$((NAIVE / 1000000)) MB naive single-stage -> $((RUN / 1000000)) MB multi-stage hardened"
    ;;
  baseline)
    echo ">>> 60 s load test on $URL ..."
    k6run 60s
    row "Load test (20 VUs, 60 s)" "$TOTAL requests, $RPS req/s, p50 $P50 ms, p95 $P95 ms, $FAILED failed"
    ;;
  deploy)
    TAG="${2:?Usage: ./deploy/stats.sh deploy <sha-tag>}"
    echo ">>> Load test running while deploying $TAG ..."
    k6run 75s & K=$!
    sleep 10
    START=$(date +%s); ./deploy/deploy.sh "$TAG"; DUR=$(( $(date +%s) - START ))
    wait "$K"
    row "Rolling deploy under load" "$TAG deployed in ${DUR}s; $FAILED of $TOTAL requests failed ($(pct "$TOTAL" "$FAILED")% success)"
    ;;
  kill)
    echo ">>> Load test running; killing one API replica after 15 s ..."
    k6run 60s & K=$!
    sleep 15; docker kill "$(docker compose ps -q api | head -1)" >/dev/null; echo ">>> replica killed"
    wait "$K"
    docker compose up -d --no-recreate api >/dev/null   # bring the replica count back to 2
    row "Replica killed under load" "$FAILED of $TOTAL requests failed ($(pct "$TOTAL" "$FAILED")% success)"
    ;;
  restore)
    ./deploy/backup.sh >/dev/null
    F=$(ls -t backups/gatepulse-*.sql.gz | head -1)
    BEFORE=$(docker compose exec -T postgres psql -U gp -d gatepulse -tAc 'select count(*) from events')
    OUT=$(echo yes | ./deploy/restore.sh "$F")
    AFTER=$(docker compose exec -T postgres psql -U gp -d gatepulse -tAc 'select count(*) from events')
    SECS=$(echo "$OUT" | grep -o 'finished in [0-9.]* s' | grep -o '[0-9.]*')
    row "Backup restore drill" "$AFTER of $BEFORE rows restored in ${SECS}s after DROP TABLE"
    ;;
  *) sed -n 2,9p "$0"; exit 1 ;;
esac
