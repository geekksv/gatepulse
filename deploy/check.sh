#!/usr/bin/env bash
# Usage: ./deploy/check.sh [compose|k3s]
# One command to check that GatePulse is healthy on this server. It only READS - it changes nothing.
# With no argument it detects the mode: k3s if the "gatepulse" namespace exists, else Docker Compose.
set -uo pipefail
cd "$(dirname "$0")/.."

GREEN=$'\e[32m'; RED=$'\e[31m'; YEL=$'\e[33m'; NC=$'\e[0m'
PASS=0; FAIL=0
ok()   { echo "  ${GREEN}OK${NC}    $*"; PASS=$((PASS + 1)); }
bad()  { echo "  ${RED}FAIL${NC}  $*"; FAIL=$((FAIL + 1)); }
info() { echo "  ${YEL}INFO${NC}  $*"; }
title(){ echo; echo "== $*"; }

MODE="${1:-}"
if [[ -z "$MODE" ]]; then
  if command -v kubectl >/dev/null && kubectl get ns gatepulse >/dev/null 2>&1; then MODE=k3s; else MODE=compose; fi
fi
DOMAIN="$(grep '^DOMAIN=' .env 2>/dev/null | cut -d= -f2)"
echo "GatePulse check - mode: $MODE - $(date '+%F %T')"

title "Server"
info "$(uptime -p), load:$(cut -d' ' -f1-3 /proc/loadavg)"
info "memory: $(free -m | awk '/Mem:/ {printf "%d/%d MB used", $3, $2}')"
DISK=$(df --output=pcent / | tail -1 | tr -dc '0-9')
[[ "$DISK" -lt 85 ]] && ok "disk usage ${DISK}%" || bad "disk usage ${DISK}% (clean up: docker system prune / old backups)"

title "Code"
if git rev-parse --git-dir >/dev/null 2>&1; then
  info "git: $(git rev-parse --abbrev-ref HEAD) @ $(git rev-parse --short HEAD) $(git status --porcelain | grep -q . && echo '(local changes!)')"
else
  info "release bundle $(cat VERSION 2>/dev/null || echo '(unknown version)') - no git checkout"
fi

if [[ "$MODE" == "compose" ]]; then
  title "Containers (Docker Compose)"
  if ! command -v docker >/dev/null; then bad "docker is not installed"; exit 1; fi
  for svc in traefik api postgres redis; do
    n=$(docker compose ps -q --status running "$svc" 2>/dev/null | wc -l)
    [[ "$n" -ge 1 ]] && ok "$svc running ($n)" || bad "$svc not running"
  done
  for c in $(docker compose ps -q api); do
    h=$(docker inspect -f '{{.State.Health.Status}}' "$c")
    [[ "$h" == healthy ]] && ok "api ${c:0:12} healthy" || bad "api ${c:0:12} is $h"
  done
  info "image: $(docker compose ps --format '{{.Image}}' api | sort -u | tr '\n' ' ')"
  info "deployed tag (.current_tag): $(cat .current_tag 2>/dev/null || echo none)"

  title "Security"
  C=$(docker compose ps -q api | head -1)
  if [[ -n "$C" ]]; then
    [[ "$(docker exec "$C" id -u)" != 0 ]] && ok "api runs as non-root (uid $(docker exec "$C" id -u))" || bad "api runs as root"
    docker exec "$C" sh -c 'touch /x' 2>/dev/null && bad "api root filesystem is writable" || ok "api root filesystem is read-only"
    [[ "$(docker inspect -f '{{.HostConfig.CapDrop}}' "$C")" == *ALL* ]] && ok "all Linux capabilities dropped" || bad "capabilities not dropped"
  fi
  docker network inspect gatepulse_backend -f '{{.Internal}}' 2>/dev/null | grep -q true \
    && ok "backend network is internal (no internet for Postgres/Redis)" || bad "backend network is not internal"
  PUB="$(docker compose port postgres 5432 2>/dev/null)"
  [[ -z "$PUB" || "$PUB" == ":0" ]] && ok "Postgres has no published port" || bad "Postgres port is published ($PUB)"

  title "Data"
  ROWS=$(docker compose exec -T postgres psql -U gp -d gatepulse -tAc 'select count(*) from events' 2>/dev/null)
  [[ -n "$ROWS" ]] && ok "database reachable, $ROWS events stored" || bad "cannot query the events table"
  LAST=$(ls -t backups/gatepulse-*.sql.gz 2>/dev/null | head -1)
  [[ -n "$LAST" ]] && info "latest backup: $LAST" || info "no backup yet (run ./deploy/backup.sh)"

  title "Observability"
  for svc in prometheus grafana loki alloy cadvisor; do
    st=$(docker compose -f docker-compose.yml -f docker-compose.observability.yml ps -a --format '{{.Status}}' "$svc" 2>/dev/null)
    case "$st" in
      Restarting*|*"Less than a second"*) bad "$svc keeps restarting - check: docker compose -f docker-compose.yml -f docker-compose.observability.yml logs $svc" ;;
      Up*) ok "$svc running" ;;
      *)   info "$svc not running (start the observability overlay)" ;;
    esac
  done
  if docker compose -f docker-compose.yml -f docker-compose.observability.yml ps -q prometheus 2>/dev/null | grep -q .; then
    UP=$(docker compose -f docker-compose.yml -f docker-compose.observability.yml exec -T prometheus \
      wget -qO- 'http://localhost:9090/api/v1/query?query=sum(up)' 2>/dev/null | grep -o '"[0-9]*"\]' | tr -dc '0-9')
    info "Prometheus targets up: ${UP:-unknown}"
  fi
  BASE="https://${DOMAIN:-localhost}"
else
  title "Pods (k3s)"
  kubectl -n gatepulse get pods -o wide --no-headers | awk '{print "  " $1, $2, $3, "restarts=" $4}'
  for d in deployment/api deployment/redis statefulset/postgres; do
    kubectl -n gatepulse rollout status "$d" --timeout=5s >/dev/null 2>&1 && ok "$d ready" || bad "$d not ready"
  done
  info "image: $(kubectl -n gatepulse get deploy api -o jsonpath='{.spec.template.spec.containers[0].image}')"
  info "HPA: $(kubectl -n gatepulse get hpa api -o jsonpath='{.status.currentReplicas} replicas (min {.spec.minReplicas}, max {.spec.maxReplicas}), cpu {.status.currentMetrics[0].resource.current.averageUtilization}% of 70%' 2>/dev/null)"

  title "Security"
  PSA=$(kubectl get ns gatepulse -o jsonpath='{.metadata.labels.pod-security\.kubernetes\.io/enforce}')
  [[ "$PSA" == restricted ]] && ok "namespace enforces Pod Security 'restricted'" || bad "Pod Security not enforced"
  for p in $(kubectl -n gatepulse get pods -o name); do
    u=$(kubectl -n gatepulse exec "${p#pod/}" -- id -u 2>/dev/null)
    [[ -n "$u" && "$u" != 0 ]] && ok "${p#pod/} runs as uid $u" || bad "${p#pod/} runs as root"
  done
  NP=$(kubectl -n gatepulse get networkpolicy --no-headers 2>/dev/null | wc -l)
  [[ "$NP" -ge 2 ]] && ok "$NP NetworkPolicies active" || bad "NetworkPolicies missing"
  [[ "$(kubectl -n kube-system get svc traefik -o jsonpath='{.spec.externalTrafficPolicy}')" == Local ]] \
    && ok "Traefik keeps real client IPs" || info "Traefik externalTrafficPolicy is not Local (apply k8s/cluster/traefik-config.yaml)"

  title "Data"
  ROWS=$(kubectl -n gatepulse exec postgres-0 -- psql -U gp -d gatepulse -tAc 'select count(*) from events' 2>/dev/null)
  [[ -n "$ROWS" ]] && ok "database reachable, $ROWS events stored" || bad "cannot query the events table"
  BASE="https://localhost"
  export WEBHOOK_SECRET="${WEBHOOK_SECRET:-$(kubectl -n gatepulse get secret gp-secrets -o jsonpath='{.data.webhook_secret}' | base64 -d)}"
fi

title "TLS certificate"
HOST="${BASE#https://}"
END=$(echo | timeout 5 openssl s_client -connect localhost:443 -servername "$HOST" 2>/dev/null \
  | openssl x509 -noout -enddate -issuer 2>/dev/null)
if [[ -n "$END" ]]; then info "$(echo "$END" | tr '\n' ' ')"; else info "no certificate on :443"; fi

title "End-to-end smoke test ($BASE)"
INSECURE_FLAG=0
curl -fsS -o /dev/null --max-time 5 "$BASE/healthz" 2>/dev/null || INSECURE_FLAG=1
if INSECURE=$INSECURE_FLAG ./deploy/smoke-test.sh "$BASE" | sed 's/^/  /'; then
  ok "smoke test passed"
else
  bad "smoke test failed"
fi
[[ "$INSECURE_FLAG" == 1 ]] && info "certificate is not trusted (self-signed or staging) - used curl -k"
curl -s --max-time 5 -k "$BASE/healthz" | sed 's/^/  live: /'; echo

echo
echo "Result: ${GREEN}${PASS} OK${NC}, ${RED}${FAIL} FAIL${NC}"
[[ "$FAIL" -eq 0 ]]
