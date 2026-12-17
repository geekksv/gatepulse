#!/usr/bin/env bash
# Usage: ./deploy/deploy.sh <image-tag>   (e.g. v1.0.0 or sha-1d8fd53)
set -euo pipefail

cd "$(dirname "$0")/.."

NEW_TAG="${1:?Usage: ./deploy/deploy.sh <image-tag>}"
if [[ ! "$NEW_TAG" =~ ^(sha-[0-9a-f]{7}|v[0-9]+(\.[0-9]+){0,2})$ ]]; then
  echo "ERROR: tag must look like sha-1a2b3c4 or v1.0.0 (got: $NEW_TAG)"
  exit 1
fi
OLD_TAG="$(cat .current_tag 2>/dev/null || echo dev)"
DOMAIN="$(grep '^DOMAIN=' .env | cut -d= -f2)"

export IMAGE="ghcr.io/geekksv/gatepulse:${NEW_TAG}"
export IMAGE_TAG="${NEW_TAG}"

if [[ "${SKIP_PULL:-0}" != "1" ]]; then
  echo ">>> Pulling ${IMAGE}..."
  docker pull "$IMAGE"
fi

OLD_IDS="$(docker compose ps -q api)"
echo ">>> Old API containers: ${OLD_IDS:-none}"

if [[ -z "$OLD_IDS" ]]; then
  # First deploy: nothing to replace, just start the whole stack with the normal 2 replicas.
  echo ">>> No running API yet -> first deploy"
  docker compose up -d --wait
  OLD_IDS=""
  SKIP_ROLLING=1
fi

if [[ "${SKIP_ROLLING:-0}" != "1" ]]; then
  echo ">>> Scaling API to 4 (2 old + 2 new) without recreating old replicas..."
  docker compose up -d --no-deps --no-recreate --scale api=4 api

  if [[ -n "$OLD_IDS" ]]; then
    NEW_IDS="$(docker compose ps -q api | grep -vxFf <(printf '%s\n' "$OLD_IDS") || true)"
  else
    NEW_IDS="$(docker compose ps -q api)"
  fi
  echo ">>> New API containers: ${NEW_IDS}"

  if [[ -z "$NEW_IDS" ]]; then
    echo "ERROR: No new containers were started."
    exit 1
  fi

  echo ">>> Waiting for new replicas to report healthy..."
  HEALTHY=0
  for i in $(seq 1 30); do
    ALL_OK=1
    ABORT=0
    for c in $NEW_IDS; do
      STATE="$(docker inspect -f '{{.State.Status}}:{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' "$c" 2>/dev/null || echo missing:none)"
      case "$STATE" in
        running:healthy) ;;
        *:unhealthy|exited:*|dead:*|missing:*)
          echo ">>> Container ${c:0:12} failed health check (${STATE})"
          ABORT=1
          ALL_OK=0
          ;;
        *)
          ALL_OK=0
          ;;
      esac
    done
    if [[ "$ALL_OK" == "1" ]]; then
      HEALTHY=1
      break
    fi
    if [[ "$ABORT" == "1" ]]; then
      break
    fi
    sleep 2
  done

  if [[ "$HEALTHY" != "1" ]]; then
    echo ">>> New version (${NEW_TAG}) unhealthy -> rollback (keep ${OLD_TAG})"
    docker rm -f $NEW_IDS >/dev/null 2>&1 || true
    exit 1
  fi

  echo ">>> New replicas healthy. Waiting 8s for Traefik health check registration..."
  sleep 8

  if [[ -n "$OLD_IDS" ]]; then
    echo ">>> Gracefully stopping and removing old replicas..."
    for c in $OLD_IDS; do docker stop -t 20 "$c" >/dev/null && docker rm "$c" >/dev/null; sleep 3; done
  fi

fi  # end of rolling update

echo ">>> Verifying live HTTPS endpoint..."
curl -fsS --retry 5 --retry-delay 2 "https://${DOMAIN}/healthz"
echo ""

# Remember the running version, so a later plain "docker compose up -d" (for example after
# adding the observability overlay) keeps this image instead of falling back to gatepulse:dev.
set_env() {
  if grep -q "^$1=" .env; then sed -i "s|^$1=.*|$1=$2|" .env; else echo "$1=$2" >> .env; fi
}
set_env IMAGE "$IMAGE"
set_env IMAGE_TAG "$IMAGE_TAG"
echo "$NEW_TAG" > .current_tag
echo ">>> Successfully deployed ${NEW_TAG} (previous: ${OLD_TAG})"
