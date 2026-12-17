# GatePulse

[![ci](https://github.com/geekksv/gatepulse/actions/workflows/ci.yml/badge.svg)](https://github.com/geekksv/gatepulse/actions/workflows/ci.yml)
[![release](https://img.shields.io/github/v/release/geekksv/gatepulse)](https://github.com/geekksv/gatepulse/releases)
![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)

**A production-hardened webhook ingestion platform.** It receives signed webhooks (GitHub/Stripe style), stores
each event exactly once, survives replica crashes and bad deploys, and alerts on SLO breaches. It runs on
**Docker Compose** behind Traefik and on **Kubernetes (k3s)**, deployed to AWS EC2.

The application is intentionally small (~150 lines of FastAPI). About 90% of the work is the platform around it:
hardened containers, a DevSecOps pipeline, zero-downtime deploys with automatic rollback, observability, backups
and Kubernetes.

## The problem

Every SaaS company receives webhooks from third parties (payments, Git pushes, alerts). A naive receiver:

- accepts **forged** events, because it does not verify the sender's signature;
- stores **duplicates**, because providers retry deliveries;
- **drops requests** on every deploy, because containers are stopped before new ones are ready;
- ships **vulnerable images**, because nothing scans them before production;
- fails **silently**, because nobody watches error rate and latency.

GatePulse solves each of these and proves it with tests, load tests and failure drills.

## Architecture

```mermaid
flowchart LR
    dev[Developer] -->|PR| gha
    subgraph gha[GitHub Actions]
        t[pytest + Hadolint + kubeconform] --> b[Buildx build] --> tr[Trivy CVE gate] --> it[Compose integration test] --> sb[Syft SBOM] --> push[Push sha-xxxxxxx to GHCR]
    end
    push -->|deploy.yml over SSH| ec2
    subgraph ec2[AWS EC2 - Ubuntu 24.04]
        sender[Webhook sender] -->|HTTPS| traefik[Traefik: TLS, rate limit, retry]
        traefik --> api1[API replica 1]
        traefik --> api2[API replica 2]
        api1 & api2 --> redis[(Redis: rate limits)]
        api1 & api2 --> pg[(PostgreSQL: events)]
        api1 & api2 -.metrics.-> prom[Prometheus] --> graf[Grafana] -->|alert| tg[Telegram]
        cad[cAdvisor] -.-> prom
        alloy[Grafana Alloy] -->|container logs| loki[Loki] --> graf
    end
```

`backend` is an **internal** Docker network: Postgres and Redis have no route to the internet and no published ports.
On Kubernetes the same isolation is done with **NetworkPolicies**.

## Features

| Area | What it does | Proof |
|---|---|---|
| Security | HMAC-SHA256 signature check (`X-Hub-Signature-256`), constant-time compare | Forged or tampered requests -> `401` |
| Correctness | Idempotent insert keyed on the delivery ID (`ON CONFLICT DO NOTHING`); invalid JSON -> `400` | Retry of the same delivery -> `200 {"duplicate": true}` |
| Abuse control | Per-client rate limit in Redis (real client IP via `X-Forwarded-For` from Traefik) + Traefik rate limit | Over limit -> `429` |
| Container hardening | Multi-stage build, non-root UID 10001, read-only root FS, `cap_drop: ALL`, `no-new-privileges` | Image size in [Measured results](#measured-results) |
| Supply chain | Hadolint, Trivy gate on fixable HIGH/CRITICAL, Syft SPDX SBOM (build artifact), immutable `sha-xxxxxxx` tags | Trivy blocked **11 HIGH Debian CVEs**, fixed before merge |
| Resilience | 2 replicas, Traefik health checks + retries, health-gated rolling deploy with automatic rollback | k6 under replica kill and rolling deploy (see below); a broken (`500`) release is rolled back automatically |
| Observability | Prometheus, cAdvisor, Loki + Alloy, Git-provisioned Grafana dashboard and alert rules | Telegram alert fires on > 1% 5xx ratio and resolves on recovery |
| Recovery | `pg_dump` backups (7-day retention, optional S3 copy) + `restore.sh` | `DROP TABLE` restore drill (see below) |
| Kubernetes | k3s: Deployment + HPA + PDB + Ingress, StatefulSet + PVC, NetworkPolicies, Pod Security `restricted` | Rolling update with `maxUnavailable: 0`, automatic `rollout undo` |

## Measured results

Measured on an AWS EC2 `t3.medium` (Ubuntu 24.04) with `./deploy/stats.sh`; raw rows in
[docs/RESULTS.md](docs/RESULTS.md). How to reproduce: [docs/RUNBOOK.md](docs/RUNBOOK.md#a12-measure-real-numbers-for-the-readme).

| Test | Result |
|---|---|
| Image size (naive single-stage -> hardened multi-stage) | _TODO: `./deploy/stats.sh image`_ |
| Load test, 20 virtual users, 60 s (req/s, p50, p95, errors) | _TODO: `./deploy/stats.sh baseline`_ |
| One API replica killed under load | _TODO: `./deploy/stats.sh kill`_ |
| Rolling deploy under load | _TODO: `./deploy/stats.sh deploy <tag>`_ |
| Backup restore after `DROP TABLE` | _TODO: `./deploy/stats.sh restore`_ |
| Vulnerabilities blocked by Trivy before merge | 11 HIGH (Debian OS packages) |
| CI pipeline duration (test -> scan -> integration -> push) | _TODO: from GitHub Actions_ |
| Alert detection (DB stopped -> Telegram "Firing") | _TODO: seconds_ |

## Screenshots

<sub>Scroll sideways to see all of them; click one to open it full size.</sub>

<table>
<tr>
<td align="center" valign="top"><a href="docs/images/01-grafana-dashboard.png"><img src="docs/images/01-grafana-dashboard.png" width="420" alt="Grafana dashboard under load"></a><br><sub><b>1.</b> Grafana dashboard under load</sub></td>
<td align="center" valign="top"><a href="docs/images/02-telegram-alert.png"><img src="docs/images/02-telegram-alert.png" width="420" alt="Telegram SLO alert: Firing / Resolved"></a><br><sub><b>2.</b> Telegram SLO alert: Firing / Resolved</sub></td>
<td align="center" valign="top"><a href="docs/images/03-github-actions.png"><img src="docs/images/03-github-actions.png" width="420" alt="CI/CD pipeline, all green"></a><br><sub><b>3.</b> CI/CD pipeline, all green</sub></td>
<td align="center" valign="top"><a href="docs/images/04-trivy-blocked.png"><img src="docs/images/04-trivy-blocked.png" width="420" alt="Trivy blocking HIGH CVEs"></a><br><sub><b>4.</b> Trivy blocking HIGH CVEs</sub></td>
<td align="center" valign="top"><a href="docs/images/05-check-sh.png"><img src="docs/images/05-check-sh.png" width="420" alt="check.sh health report on EC2"></a><br><sub><b>5.</b> check.sh health report on EC2</sub></td>
<td align="center" valign="top"><a href="docs/images/06-k6-results.png"><img src="docs/images/06-k6-results.png" width="420" alt="k6: load, replica kill, rolling deploy"></a><br><sub><b>6.</b> k6: load, replica kill, rolling deploy</sub></td>
<td align="center" valign="top"><a href="docs/images/07-k3s-pods-hpa.png"><img src="docs/images/07-k3s-pods-hpa.png" width="420" alt="k3s pods, HPA, Ingress"></a><br><sub><b>7.</b> k3s pods, HPA, Ingress</sub></td>
<td align="center" valign="top"><a href="docs/images/08-network-policy.png"><img src="docs/images/08-network-policy.png" width="420" alt="NetworkPolicy drill: BLOCKED"></a><br><sub><b>8.</b> NetworkPolicy drill: BLOCKED</sub></td>
</tr>
</table>

## Step-by-step guides

- **[docs/DEPLOY.md](docs/DEPLOY.md)** - three ways to run it: local test, AWS via `git clone`, AWS via
  `docker pull` only (release bundle, no source code on the server).

The complete guide from an empty server to a finished deployment (Compose, monitoring, alerts, real
measurements, k3s, every Learner Lab session, troubleshooting) is in **[docs/RUNBOOK.md](docs/RUNBOOK.md)**.
`./deploy/check.sh` prints a health report of everything on the server.

## Quick start (local, Docker Compose)

```bash
git clone https://github.com/geekksv/gatepulse.git && cd gatepulse
mkdir -p secrets
openssl rand -hex 32 > secrets/webhook_secret      # shared secret with the webhook sender
openssl rand -hex 16 > secrets/db_password
chmod 644 secrets/*                                 # containers run as non-root and must read them
cp .env.example .env                                # edit DOMAIN, ACME_EMAIL, GRAFANA_PASSWORD

docker build -t gatepulse:dev .
docker compose up -d --wait                         # Traefik + 2 API replicas + Postgres + Redis
INSECURE=1 ./deploy/smoke-test.sh https://localhost # 5 end-to-end checks

# Observability (Prometheus, cAdvisor, Loki, Alloy, Grafana on http://127.0.0.1:3000)
docker compose -f docker-compose.yml -f docker-compose.observability.yml up -d
```

Expected smoke test output:

```text
PASS  GET /healthz -> 200
PASS  signed event (new) -> 201
PASS  same event again (duplicate) -> 200
PASS  body says duplicate:true
PASS  wrong signature -> 401
PASS  invalid JSON (signed) -> 400
```

## Deploy

**Docker Compose on EC2** (HTTPS via Let's Encrypt on a DuckDNS name):

```bash
./deploy/deploy.sh sha-1a2b3c4     # scale 2 -> 4, wait for healthy, remove old, verify, else roll back
./deploy/backup.sh                  # pg_dump -> backups/ (and S3 if BACKUP_S3_BUCKET is set)
./deploy/restore.sh backups/gatepulse-<date>.sql.gz
```

**Kubernetes (k3s)**:

```bash
kubectl apply -f k8s/cluster/traefik-config.yaml   # once: keep real client IPs (rate limiting)
kubectl create namespace gatepulse
kubectl -n gatepulse create secret generic gp-secrets \
  --from-file=webhook_secret=secrets/webhook_secret --from-file=db_password=secrets/db_password
./deploy/k8s-deploy.sh sha-1a2b3c4  # kubectl apply -k k8s/ with that image; rollout undo on failure
INSECURE=1 ./deploy/smoke-test.sh https://localhost
```

**From GitHub**: Actions -> `deploy` -> Run workflow -> tag `sha-xxxxxxx`, target `k3s` or `compose`.
It needs the secrets `DEPLOY_HOST`, `DEPLOY_SSH_KEY` and (recommended) `DEPLOY_KNOWN_HOSTS`. The AWS Learner
Lab stops the instance after each session and the public IP changes, so the workflow first checks that the
server is reachable and fails with a clear message if it is not.

## Design decisions and trade-offs

- **Traefik instead of plain Nginx**: it discovers containers from Docker labels, removes unhealthy replicas
  automatically, retries failed requests and renews Let's Encrypt certificates, without config reloads.
- **Read-only root filesystem + non-root user**: an attacker who gets code execution cannot modify the app or
  install tools. Only `/tmp` (tmpfs) is writable.
- **Trivy gates the build** with `ignore-unfixed`: block what we can actually fix, do not block on CVEs that
  have no patch yet.
- **Immutable `sha-` tags, never `latest`**: every deploy and rollback points to an exact, scanned image.
- **Rolling deploy script for Compose** (scale to 4, health-gate, remove old): Compose has no built-in rolling
  update. Kubernetes does, which is one reason for the k3s version.
- **Liveness vs readiness**: `/livez` only checks the process; `/healthz` checks Postgres and Redis. If the
  database goes down, pods leave the load balancer but are **not** restarted in a loop.
- **Async I/O + connection pool**: one Postgres pool per process (`psycopg_pool`) and async Redis, so a slow
  database call does not block the event loop.
- **Single EC2 instance**: fits the AWS Academy Learner Lab budget. The trade-off is no high availability
  across machines; the next step would be multi-node k3s or EKS.

## What broke and how I fixed it

| Problem | Root cause | Fix |
|---|---|---|
| CI failed with 11 HIGH CVEs | Debian packages in `python:3.12-slim` were behind | `apt-get upgrade` in the runtime stage; Trivy now passes |
| Requests failed while a replica was killed | Traefik kept sending traffic until its health check noticed | 2 s health checks + Traefik `retry` middleware -> 99.52% success |
| Telegram alerts were not delivered | Grafana provisioning read the numeric chat ID as a number | Force it to a string in `contactpoints.yml` |
| PR builds failed: "cache write denied" | PR tokens cannot write the GitHub Actions cache | Only pushes to `main` write the build cache |
| Rate limit was shared by all senders | Behind Traefik, every request came from Traefik's IP | Uvicorn `--proxy-headers` reads the real client IP from `X-Forwarded-For` |
| On k3s every sender had the same IP | ServiceLB forwards via its own pod (externalTrafficPolicy=Cluster) | Traefik service set to externalTrafficPolicy=Local |
| API crashed: `PermissionError` on `/run/secrets` | Secret files were `chmod 600`; Compose bind-mounts them with host permissions and the API runs as UID 10001 | `chmod 644` inside the private home folder |
| No HTTPS certificate | Empty `ACME_EMAIL` fell back to `admin@example.com`, which Let's Encrypt rejects | Email is optional; no fake default |
| Postgres CrashLoopBackOff on a fresh k3s volume | Non-root Postgres (UID 70) cannot take ownership of a root-owned volume | `PGDATA` in a sub-folder that Postgres creates itself |
| A DB outage could restart every API pod | Liveness probe used `/healthz`, which checks the DB | Separate `/livez` for liveness |

## Repository structure

```text
app/                 FastAPI service (main.py) and HMAC verification (security.py)
docs/                RUNBOOK.md (step-by-step), DEPLOY.md (3 deploy methods), RESULTS.md, images/
tests/               pytest: signature, idempotency, 400/401/429, probes, metrics labels
deploy/              deploy.sh, k8s-deploy.sh, check.sh, stats.sh, smoke-test.sh, backup.sh, restore.sh, k8s-backup.sh,
                     send.sh, load.js (k6), init.sql
k8s/                 Kustomize: namespace, api (Deployment/Service/Ingress/HPA/PDB), postgres, redis,
                     network policies
observability/       Prometheus, Alloy, Grafana datasources, dashboard and alert rules (provisioned from Git)
.github/workflows/   ci.yml (test -> build -> scan -> integration -> SBOM -> push), deploy.yml,
                     release.yml (promote image to vX.Y.Z + bundle + install test), cleanup-packages.yml
```

## Run cost and clean up

Runs on one `t3.medium` (Compose + observability, or k3s). In the Learner Lab, stop the instance at the end of
each session and terminate it when finished: `aws ec2 terminate-instances --instance-ids <id>`.

## Future work

- cert-manager + real domain for TLS on the k3s Ingress
- Argo CD (GitOps) instead of the SSH deploy job
- Signed images with Cosign and an admission policy that only allows signed images
- Multi-node k3s and Postgres replication for high availability

## License

MIT
