#!/usr/bin/env bash
# Usage: ./deploy/backup.sh
# Daily cron example: 0 2 * * * /home/ubuntu/gatepulse/deploy/backup.sh >> /home/ubuntu/backup.log 2>&1
# Optional off-server copy: put BACKUP_S3_BUCKET=my-bucket in .env (needs the AWS CLI and
# an instance profile such as LabInstanceProfile that can write to that bucket).
set -euo pipefail
cd "$(dirname "$0")/.."
BACKUP_S3_BUCKET="$(grep '^BACKUP_S3_BUCKET=' .env 2>/dev/null | cut -d= -f2 || true)"

mkdir -p backups
F="backups/gatepulse-$(date +%F-%H%M%S).sql.gz"
docker compose exec -T postgres pg_dump -U gp -d gatepulse | gzip > "$F"
gzip -t "$F"                                   # fail loudly if the archive is broken
find backups -name '*.sql.gz' -mtime +7 -delete
ls -lh "$F"
echo "Backup saved: $F"

if [[ -n "$BACKUP_S3_BUCKET" ]]; then
  aws s3 cp "$F" "s3://${BACKUP_S3_BUCKET}/gatepulse/$(basename "$F")"
  echo "Copied to s3://${BACKUP_S3_BUCKET}/gatepulse/"
fi
