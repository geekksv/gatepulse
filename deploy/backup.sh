#!/usr/bin/env bash
# Daily cron example: 0 2 * * * ~/gatepulse/deploy/backup.sh
set -euo pipefail
cd ~/gatepulse
mkdir -p backups
F="backups/gatepulse-$(date +%F-%H%M%S).sql.gz"
docker compose exec -T postgres pg_dump -U gp -d gatepulse | gzip > "$F"
find backups -name '*.sql.gz' -mtime +7 -delete
ls -lh "$F"
echo "Backup saved: $F"
