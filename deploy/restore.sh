#!/usr/bin/env bash
# Usage: ./deploy/restore.sh backups/gatepulse-2026-12-17-020000.sql.gz
# Restores a pg_dump backup into the running Compose Postgres. Existing tables are replaced.
set -euo pipefail
cd "$(dirname "$0")/.."
F="${1:?Usage: ./deploy/restore.sh <backup.sql.gz>}"
[[ -f "$F" ]] || { echo "ERROR: $F not found"; exit 1; }

read -r -p "This replaces the events table with $F. Type yes to continue: " ok
[[ "$ok" == "yes" ]] || { echo "Cancelled."; exit 1; }

START=$(date +%s.%N)
docker compose exec -T postgres psql -U gp -d gatepulse -v ON_ERROR_STOP=1 \
  -c "DROP TABLE IF EXISTS events CASCADE;"
gunzip -c "$F" | docker compose exec -T postgres psql -U gp -d gatepulse -v ON_ERROR_STOP=1 -q
END=$(date +%s.%N)

docker compose exec -T postgres psql -U gp -d gatepulse -c "SELECT count(*) AS rows FROM events;"
awk -v s="$START" -v e="$END" 'BEGIN { printf "Restore finished in %.3f s\n", e - s }'
