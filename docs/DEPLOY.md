# Deploying GatePulse: 3 ways

| | Method 1: Local test | Method 2: AWS via `git clone` | Method 3: AWS via `docker pull` |
|---|---|---|---|
| Where | Your laptop / Ubuntu VM | EC2 instance | EC2 instance |
| Needs git? | yes | yes | **no** |
| Image | built on your machine | pulled from GHCR (or built) | pulled from GHCR |
| HTTPS | self-signed (`curl -k`) | Let's Encrypt | Let's Encrypt |
| Best for | trying changes before a PR | developing on the server, full CI/CD | "production style": only the release is installed |

All three run the same Docker Compose stack: Traefik + 2 API replicas + PostgreSQL + Redis (+ optional
monitoring). Requirements for every method: Linux with Docker Engine and the Compose plugin
(`curl -fsSL https://get.docker.com | sudo sh`, then `sudo usermod -aG docker $USER` and log in again).

Images on GHCR: `ghcr.io/geekksv/gatepulse:v1.0.0` (also `:v1` and `:latest`). Every commit on `main` is also
published as `:sha-<7 chars>` by CI.

---

## Method 1 - Local test (no cloud, no domain)

```bash
git clone https://github.com/geekksv/gatepulse.git && cd gatepulse

mkdir -p secrets
openssl rand -hex 32 > secrets/webhook_secret
openssl rand -hex 16 > secrets/db_password
chmod 644 secrets/*                     # containers run as non-root and must be able to read them

cp .env.example .env
sed -i "s|^DOMAIN=.*|DOMAIN=localhost|" .env

docker build -t gatepulse:dev .         # builds for YOUR CPU (also works on Apple silicon / ARM VMs)
docker compose up -d --wait             # IMAGE is empty in .env -> uses gatepulse:dev
INSECURE=1 ./deploy/smoke-test.sh https://localhost
./deploy/check.sh
```

You should see 6 `PASS` lines and `Result: ... 0 FAIL`. Traefik uses its self-signed certificate on
localhost (Let's Encrypt cannot issue for `localhost`), so `check.sh` reports "certificate is not trusted" -
that is expected locally.

Optional, same as on the server:

```bash
# Monitoring (set GRAFANA_PASSWORD, TELEGRAM_BOT_TOKEN and TELEGRAM_CHAT_ID in .env first)
docker compose -f docker-compose.yml -f docker-compose.observability.yml up -d
# Grafana: http://127.0.0.1:3000

# Load test
k6 run -e URL=https://localhost/healthz -e INSECURE=1 deploy/load.js

# Test a change: edit app/, rebuild, recreate the API containers
docker build -t gatepulse:dev . && docker compose up -d api
```

Run the Python tests without Docker:

```bash
python3 -m venv .venv && .venv/bin/pip install -r app/requirements.txt pytest httpx && .venv/bin/pytest -v
```

Clean up: `docker compose -f docker-compose.yml -f docker-compose.observability.yml down -v`

---

## Method 2 - AWS EC2 via `git clone`

The full, tested walk-through is [RUNBOOK.md](RUNBOOK.md) Part A. Short version:

```bash
git clone https://github.com/geekksv/gatepulse.git ~/gatepulse && cd ~/gatepulse
mkdir -p secrets && openssl rand -hex 32 > secrets/webhook_secret && openssl rand -hex 16 > secrets/db_password
chmod 644 secrets/*
cp .env.example .env && nano .env       # DOMAIN, GRAFANA_PASSWORD, TELEGRAM_*

./deploy/deploy.sh v1.0.0               # pulls ghcr.io/geekksv/gatepulse:v1.0.0, starts, verifies HTTPS
./deploy/check.sh
```

Deploy any other version the same way: `./deploy/deploy.sh sha-1a2b3c4` (a commit on main) or
`./deploy/deploy.sh v1.0.1` (a later release). It is a rolling update with automatic rollback.

To run code that is not published yet (your own branch), build on the server instead of pulling:

```bash
git checkout my-branch
docker build -t gatepulse:dev .
sed -i "s|^IMAGE=.*|IMAGE=gatepulse:dev|" .env && docker compose up -d
```

Kubernetes from the clone: [RUNBOOK.md](RUNBOOK.md) Part B (`./deploy/k8s-deploy.sh v1.0.0`).

---

## Method 3 - AWS EC2 via `docker pull` only (release bundle, no git)

Every release has a small bundle attached (`gatepulse-v1.0.0.tar.gz`): the Compose files, deploy scripts,
monitoring config and Kubernetes manifests - **no application source code**. The application arrives only as
the CI-tested image from GHCR. CI installs this bundle on a clean machine for every release, so this path is
tested.

```bash
cd ~
curl -fsSL -o gatepulse.tar.gz \
  https://github.com/geekksv/gatepulse/releases/download/v1.0.0/gatepulse-v1.0.0.tar.gz
tar xzf gatepulse.tar.gz && cd gatepulse
cat VERSION                             # v1.0.0

mkdir -p secrets && openssl rand -hex 32 > secrets/webhook_secret && openssl rand -hex 16 > secrets/db_password
chmod 644 secrets/*
cp .env.example .env && nano .env       # IMAGE is already ghcr.io/geekksv/gatepulse:v1.0.0
                                        # set DOMAIN, GRAFANA_PASSWORD, TELEGRAM_*

docker compose pull                     # downloads the images (API, Traefik, Postgres, Redis)
docker compose up -d --wait
./deploy/check.sh                       # works without git ("release bundle v1.0.0")
```

Monitoring: `docker compose -f docker-compose.yml -f docker-compose.observability.yml up -d`.

Upgrade to a later release: `./deploy/deploy.sh v1.0.1` (rolling update, rollback on failure).

Kubernetes from the bundle (k3s installed as in RUNBOOK B1):

```bash
kubectl apply -f k8s/cluster/traefik-config.yaml
kubectl create namespace gatepulse
kubectl -n gatepulse create secret generic gp-secrets \
  --from-file=webhook_secret=secrets/webhook_secret --from-file=db_password=secrets/db_password
./deploy/k8s-deploy.sh v1.0.0
```

Just look at the image without running the stack:

```bash
docker pull ghcr.io/geekksv/gatepulse:v1.0.0
docker image inspect ghcr.io/geekksv/gatepulse:v1.0.0 --format '{{.Config.User}} {{.Size}}'   # 10001 <bytes>
```

---

## Releasing a new version (maintainer)

1. Merge the PR; wait for `ci` on `main` to be green (it publishes `sha-<commit>`).
2. GitHub -> Releases -> Draft a new release -> tag `v1.0.1` on `main` -> Publish.
3. The `release` workflow promotes that commit's image to `v1.0.1`, `v1`, `latest`, attaches the bundle and
   the SBOM, then installs the bundle on a clean runner and runs the smoke test.
4. Optional: Actions -> `cleanup-packages` -> keep tag `v1.0.1` -> first with dry run, then without, to delete
   older image versions from GHCR.
