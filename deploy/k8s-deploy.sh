#!/usr/bin/env bash
# Usage: ./deploy/k8s-deploy.sh <image-tag>     (e.g. sha-1d8fd53)
# Zero-downtime rolling update on k3s; automatic "rollout undo" if the new pods never get ready.
set -euo pipefail
cd "$(dirname "$0")/.."

TAG="${1:?Usage: ./deploy/k8s-deploy.sh <image-tag>}"
[[ "$TAG" =~ ^sha-[0-9a-f]{7}$ ]] || { echo "ERROR: tag must look like sha-1a2b3c4"; exit 1; }
IMAGE="ghcr.io/geekksv/gatepulse:${TAG}"
NS=gatepulse

# Render the manifests and swap the tag pinned in k8s/kustomization.yaml for the new one
# (image + APP_VERSION), then apply once -> exactly one rolling update.
PINNED="$(awk '/newTag:/ {print $2}' k8s/kustomization.yaml)"
echo ">>> Applying manifests with ${IMAGE} (pinned in Git: ${PINNED})"
kubectl kustomize k8s/ | sed "s/${PINNED}/${TAG}/g" | kubectl apply -f -

if ! kubectl -n "$NS" rollout status deployment/api --timeout=120s; then
  echo ">>> New version not ready in 120s -> rollout undo"
  kubectl -n "$NS" rollout undo deployment/api
  kubectl -n "$NS" rollout status deployment/api --timeout=120s
  exit 1
fi

echo ">>> Live check through the Ingress"
curl -fsS --retry 5 --retry-delay 2 http://localhost/healthz; echo
echo ">>> Deployed ${TAG}"
