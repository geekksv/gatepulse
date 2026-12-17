# GatePulse

Production-hardened webhook ingestion platform built with **FastAPI**, **PostgreSQL**, **Redis**, **Traefik**, **Docker**, **GitHub Actions**, **Prometheus / cAdvisor / Loki / Alloy / Grafana**, and **Kubernetes (`k3s`)**.

## Key Features & Verified Benchmarks

* **Webhook Ingestion, Signature Verification & Idempotency:** HMAC-SHA256 validation (`401` on invalid/missing signature), per-sender rate limiting via Redis, and PostgreSQL idempotent inserts (`201` on new delivery ID, `200` with `"duplicate": true` on retry).
* **Container Hardening & Size Reduction:** Multi-stage Docker build running as non-root `UID 10001` with `read_only: true`, `tmpfs: /tmp`, `cap_drop: [ALL]`, and `no-new-privileges:true`, reducing image footprint from **1.75 GB** to **275 MB**.
* **DevSecOps CI/CD:** GitHub Actions pipeline running `pytest`, `Hadolint` (`v3.5.0`), Docker Buildx with GHA cache, `Trivy` (`v0.36.0`) failing on fixable `HIGH`/`CRITICAL` CVEs (caught and patched **11 HIGH Debian OS CVEs**), `Syft` SPDX SBOM generation, and immutable commit-SHA (`sha-<short>`) image pushes to GHCR, paired with `deploy/deploy.sh` (health-gated rolling deploy with automatic rollback) and `deploy.yml`.
* **Resilience & Rolling Deploys:** Verified **99.52%** request success (`1,870 / 1,879` in `k6`) during a live API replica kill, automatic rollback on unhealthy (`HTTP 500`) releases, and zero-downtime `k3s` rolling updates (`maxUnavailable: 0`) + `kubectl rollout undo`.
* **Observability & SLO Alerting:** Prometheus, `cAdvisor` (`0.56.2`), `Loki` (`3.1.0`), `Grafana Alloy` (`v1.23.0`), and Git-provisioned `Grafana` (`11.1.0`) dashboards with automated Telegram SLO alerts (`Firing` on > 1% 5xx error ratio, `Resolved` on recovery).
* **Backup & Recovery:** `deploy/backup.sh` (`pg_dump` + `gzip` + 7-day retention) verified with a `DROP TABLE` disaster recovery drill restoring all rows in **0.229s**.

## Repository Structure

* `app/` — FastAPI ingestion service, signature verification, and unit tests (`tests/`)
* `deploy/` — `deploy.sh` (zero-downtime rolling deploy + rollback), `backup.sh`, `send.sh`, and `load.js` (`k6`)
* `observability/` — Prometheus, Grafana Alloy, and Git-provisioned Grafana datasources, dashboards, and alert rules
* `k8s/` — Kubernetes (`k3s`) manifests (`StatefulSet` + PVC for PostgreSQL, `Deployment` + `Service` for Redis, `Deployment` + `Service` + `Ingress` + `HPA` for API)
* `.github/workflows/` — `ci.yml` and `deploy.yml`
