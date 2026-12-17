#!/usr/bin/env bash
# Usage: ./deploy/k8s-deploy.sh <image-tag>     (e.g. v1.0.0 or sha-1d8fd53)
# Zero-downtime rolling update on k3s; automatic "rollout undo" if the new pods never get ready.
set -euo pipefail
cd "$(dirname "$0")/.."

TAG="${1:?Usage: ./deploy/k8s-deploy.sh <image-tag>}"
[[ "$TAG" =~ ^(sha-[0-9a-f]{7}|v[0-9]+(\.[0-9]+){0,2})$ ]] || { echo "ERROR: tag must look like sha-1a2b3c4 or v1.0.0"; exit 1; }
IMAGE="ghcr.io/geekksv/gatepulse:${TAG}"
NS=gatepulse

# Render the manifests and swap the tag pinned in k8s/kustomization.yaml for the new one
# (image + APP_VERSION), then apply once -> exactly one rolling update.
PINNED="$(awk '/newTag:/ {print $2}' k8s/kustomization.yaml)"
echo ">>> Applying manifests with ${IMAGE} (pinned in Git: ${PINNED})"
kubectl kustomize k8s/ | sed "s/${PINNED}/${TAG}/g" | kubectl apply -f -

# First install: also wait for the database, and allow time for image downloads.
kubectl -n "$NS" rollout status statefulset/postgres --timeout=300s
kubectl -n "$NS" rollout status deployment/redis --timeout=180s

if ! kubectl -n "$NS" rollout status deployment/api --timeout=180s; then
  REVISIONS=$(kubectl -n "$NS" get rs -l app=api --no-headers | wc -l)
  if [[ "$REVISIONS" -gt 1 ]]; then
    echo ">>> New version not ready in 180s -> rollout undo"
    kubectl -n "$NS" rollout undo deployment/api
    kubectl -n "$NS" rollout status deployment/api --timeout=180s
  else
    echo ">>> First deploy is not ready - nothing to roll back to. Debug with:"
    echo "    kubectl -n $NS get pods; kubectl -n $NS describe pod <name>; kubectl -n $NS logs <name>"
  fi
  exit 1
fi

echo ">>> Live check through the Ingress"
curl -fsS --retry 5 --retry-delay 2 http://localhost/healthz; echo
echo ">>> Deployed ${TAG}"
