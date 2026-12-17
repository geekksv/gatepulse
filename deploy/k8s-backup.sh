#!/usr/bin/env bash
# Usage: ./deploy/k8s-backup.sh          (backup of the k3s Postgres StatefulSet)
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p backups
F="backups/k8s-gatepulse-$(date +%F-%H%M%S).sql.gz"
kubectl -n gatepulse exec postgres-0 -- pg_dump -U gp -d gatepulse | gzip > "$F"
gzip -t "$F"
find backups -name 'k8s-*.sql.gz' -mtime +7 -delete
ls -lh "$F"
