# GatePulse Runbook: from an empty server to a finished project

Every step below was run end to end on a fresh **Ubuntu 24.04 t3.medium** in the AWS Academy Learner Lab
(us-east-1). Lines starting with `#` are comments. "You should see" tells you what success looks like.

- **Part A**: Docker Compose (HTTPS, monitoring, alerts, deploys, backups, measured results)
- **Part B**: Kubernetes (k3s) on the same server
- **Part C**: every new Learner Lab session, the GitHub deploy button, troubleshooting

Compose and k3s both use ports 80 and 443, so run **one at a time**.

---

## Part A - Docker Compose

### A0. Before you start (on your laptop)

1. Start the Learner Lab, open the EC2 console, start the instance, copy its **Public IPv4 address**.
2. Security group inbound rules: `22` from **My IP**, `80` and `443` from `0.0.0.0/0`.
3. Connect:

```bash
chmod 400 ~/.ssh/gp_ksv.pem
ssh -i ~/.ssh/gp_ksv.pem ubuntu@<PUBLIC-IP>
```

### A1. Install the tools (on the server)

```bash
sudo apt-get update && sudo apt-get upgrade -y
sudo apt-get install -y git gh python3 openssl
curl -fsSL https://get.docker.com | sudo sh        # Docker Engine + Compose plugin
sudo usermod -aG docker ubuntu                     # run docker without sudo...
exit                                               # ...after logging in again
```

Log in again, then:

```bash
docker --version && docker compose version         # You should see: Docker version 2x / Compose v2.x
sudo snap install k6                               # load-testing tool used by deploy/stats.sh
k6 version
```

### A2. Git identity and GitHub login

```bash
git config --global user.name  "Keshav"
git config --global user.email "256077514+geekksv@users.noreply.github.com"   # links commits to geekksv
gh auth login          # GitHub.com -> HTTPS -> Login with a web browser -> paste the code
gh auth status         # You should see: Logged in to github.com account geekksv
```

### A3. Clone the repository

```bash
git clone https://github.com/geekksv/gatepulse.git ~/gatepulse
cd ~/gatepulse
git log --oneline -1
```

### A4. A domain name for HTTPS

Let's Encrypt only issues certificates for names, not raw IPs. Pick one:

- **DuckDNS (recommended, keeps the same name)**: log in at duckdns.org, create `keshav-gp`, copy your token.
  Point it at this server (repeat every session, because the IP changes):

  ```bash
  curl "https://www.duckdns.org/update?domains=keshav-gp&token=<DUCKDNS-TOKEN>&ip="
  # You should see: OK
  ```

  Your domain is `keshav-gp.duckdns.org`.

- **sslip.io (no sign-up)**: the IP written with dashes, for example `98-91-129-48.sslip.io`.
  It changes when the IP changes.

### A5. Secrets and settings

```bash
mkdir -p secrets
openssl rand -hex 32 > secrets/webhook_secret     # shared secret with webhook senders
openssl rand -hex 16 > secrets/db_password
chmod 644 secrets/*        # NOT 600: the containers run as non-root users and must read these files.
                           # Your home folder is already private (drwxr-x---).
cp .env.example .env
nano .env
```

Fill in `.env`:

| Setting | Value |
|---|---|
| `DOMAIN` | `keshav-gp.duckdns.org` (or the sslip.io name) |
| `ACME_EMAIL` | your real email, or leave empty (never an example.com address - Let's Encrypt rejects it) |
| `GRAFANA_PASSWORD` | any strong password (`openssl rand -hex 8`) |
| `TELEGRAM_BOT_TOKEN`, `TELEGRAM_CHAT_ID` | see A6 - **required before A9**, Grafana will not start without them |

### A6. Telegram bot for alerts (free, 3 minutes)

1. In Telegram, open **@BotFather** -> `/newbot` -> choose a name -> copy the **token** into `TELEGRAM_BOT_TOKEN`.
2. Send any message to your new bot, then on the server:

```bash
curl -s "https://api.telegram.org/bot<TOKEN>/getUpdates" | grep -o '"chat":{"id":[0-9-]*'
# You should see: "chat":{"id":123456789  -> put the number into TELEGRAM_CHAT_ID
```

### A7. First deploy

CI publishes an image for every commit on `main`, tagged `sha-<first 7 characters of the commit>`.

```bash
TAG=sha-$(git rev-parse HEAD | cut -c1-7)
gh run list --branch main -L 1          # the latest "ci" run must show "success" before you deploy it
./deploy/deploy.sh "$TAG"
```

You should see (first deploy):

```text
>>> No running API yet -> first deploy
>>> Verifying live HTTPS endpoint...
{"status":"ok","version":"sha-xxxxxxx"}
>>> Successfully deployed sha-xxxxxxx (previous: dev)
```

The first certificate can take up to a minute. If you see `self-signed certificate`, wait 30 s and run the
same command again (it does a rolling update). `docker compose logs traefik | grep -i acme` shows why.

### A8. Check everything

```bash
./deploy/check.sh                                    # full health report, read-only
./deploy/send.sh "https://$(grep ^DOMAIN= .env | cut -d= -f2)/v1/events"   # one signed webhook -> HTTP 201
```

`check.sh` should end with `Result: N OK, 0 FAIL`. Also open `https://<your-domain>/healthz` in a browser:
you should see a padlock and `{"status":"ok",...}`.

### A9. Monitoring (Prometheus, cAdvisor, Loki, Alloy, Grafana)

```bash
docker compose -f docker-compose.yml -f docker-compose.observability.yml up -d
./deploy/check.sh          # "Observability" section: all OK, "Prometheus targets up: 4"
```

Grafana only listens on the server itself (safer). Open it through an SSH tunnel from your **laptop**:

```bash
ssh -i ~/.ssh/gp_ksv.pem -L 3000:127.0.0.1:3000 ubuntu@<PUBLIC-IP>
# then browse to http://localhost:3000  (user admin, password = GRAFANA_PASSWORD)
```

Dashboards -> **GatePulse Production Overview**. Generate traffic so the graphs move:

```bash
k6 run -e URL="https://$(grep ^DOMAIN= .env | cut -d= -f2)/healthz" deploy/load.js
```

**Fire a real alert** (for your screenshot): make the database unavailable for 3 minutes. Health checks then
fail with `500`, the 5xx ratio goes above 1%, and Telegram receives **Firing**, then **Resolved**.

```bash
docker compose stop postgres; sleep 180; docker compose start postgres
```

### A10. Deploy a new version (rolling update with automatic rollback)

After a PR is merged and CI on `main` is green:

```bash
cd ~/gatepulse && git pull
./deploy/deploy.sh sha-$(git rev-parse HEAD | cut -c1-7)
```

It starts 2 new replicas next to the 2 old ones, waits until they are healthy, then removes the old ones.
If the new ones are unhealthy it removes them and keeps the old version running.

### A11. Backups

```bash
./deploy/backup.sh                                 # backups/gatepulse-<date>.sql.gz
./deploy/restore.sh backups/gatepulse-<date>.sql.gz    # asks "yes" first
crontab -e    # daily at 02:00:  0 2 * * * /home/ubuntu/gatepulse/deploy/backup.sh >> /home/ubuntu/backup.log 2>&1
```

### A12. Measure REAL numbers for the README

Run these with the stack (and ideally monitoring) running. Each prints a Markdown row and appends it to
`docs/RESULTS.md`:

```bash
./deploy/stats.sh image                 # naive vs hardened image size
./deploy/stats.sh baseline              # 60 s load test: req/s, p50, p95, errors
./deploy/stats.sh kill                  # success rate while one API replica is killed
./deploy/stats.sh deploy sha-xxxxxxx    # failed requests during a rolling deploy (use the current tag)
./deploy/stats.sh restore               # restore time after DROP TABLE
cat docs/RESULTS.md
```

Example from the test run (t3.medium, 2026-12-17) - **use your own numbers**:

| Test | Result |
|---|---|
| Image size | 1753 MB naive single-stage -> 317 MB multi-stage hardened |
| Load test (20 VUs, 60 s) | 2344 requests, 38.8 req/s, p50 6.3 ms, p95 47.4 ms, 0 failed |
| Replica killed under load | 2 of 2277 requests failed (99.91% success) |
| Rolling deploy under load | deployed in 31 s; 1 of 2867 requests failed (99.97% success) |
| Backup restore drill | 5 of 5 rows restored in 0.438 s after DROP TABLE |

Also collect, by hand:

- **CI time**: GitHub -> Actions -> latest `ci` run on main -> total duration.
- **Trivy**: the number of HIGH/CRITICAL CVEs it blocked (the first failing run) - you already have "11 HIGH".
- **Alert detection time**: time between `docker compose stop postgres` and the Telegram "Firing" message.

Screenshots: the README gallery already points at these files - **replace each placeholder with your own
screenshot using exactly the same file name** (PNG, ideally 1280x720 or larger):

| File | What to capture |
|---|---|
| `docs/images/01-grafana-dashboard.png` | Grafana "GatePulse Production Overview" while `k6` runs |
| `docs/images/02-telegram-alert.png` | Telegram: the Firing and the Resolved message |
| `docs/images/03-github-actions.png` | GitHub Actions: a green `ci` run (test + build jobs) |
| `docs/images/04-trivy-blocked.png` | The old run where Trivy failed the build (Actions history, PR #2 era) |
| `docs/images/05-check-sh.png` | Terminal: `./deploy/check.sh` ending with 0 FAIL |
| `docs/images/06-k6-results.png` | Terminal: `cat docs/RESULTS.md` after the stats runs |
| `docs/images/07-k3s-pods-hpa.png` | Terminal: `kubectl -n gatepulse get pods,hpa,ingress,networkpolicy` |
| `docs/images/08-network-policy.png` | Terminal: the NetworkPolicy drill printing BLOCKED |

On a Mac: `Cmd+Shift+4` then drag (saved to the Desktop). Copy to the server, or commit from your laptop clone.
From the laptop to the server: `scp -i ~/.ssh/gp_ksv.pem ~/Desktop/shot.png ubuntu@<IP>:~/gatepulse/docs/images/01-grafana-dashboard.png`

Then put the numbers into `README.md` (the "Measured results" table) and open a PR:

```bash
git checkout -b docs/real-results
nano README.md
git add README.md docs/RESULTS.md docs/images
git commit -m "docs: measured results and screenshots"
git push -u origin docs/real-results
gh pr create --fill
```

---

## Part B - Kubernetes (k3s) on the same server

### B1. Stop Compose and install k3s

```bash
cd ~/gatepulse
docker compose -f docker-compose.yml -f docker-compose.observability.yml down    # frees ports 80/443
curl -sfL https://get.k3s.io | sh -s - --write-kubeconfig-mode 644
kubectl get nodes                       # You should see: ... Ready   control-plane
```

### B2. Deploy

```bash
kubectl apply -f k8s/cluster/traefik-config.yaml          # keep real client IPs (rate limiting)
kubectl create namespace gatepulse
kubectl -n gatepulse create secret generic gp-secrets \
  --from-file=webhook_secret=secrets/webhook_secret --from-file=db_password=secrets/db_password
./deploy/k8s-deploy.sh sha-$(git rev-parse HEAD | cut -c1-7)
```

You should see:

```text
deployment "redis" successfully rolled out
deployment "api" successfully rolled out
{"status":"ok","version":"sha-xxxxxxx"}
>>> Deployed sha-xxxxxxx
```

### B3. Check and prove it

```bash
./deploy/check.sh                       # detects k3s; should end with 0 FAIL
kubectl -n gatepulse get pods,svc,ingress,hpa,pdb,networkpolicy
```

Drills worth a screenshot and a README line:

```bash
# Rolling update + rollback
./deploy/k8s-deploy.sh sha-<another-tag>
kubectl -n gatepulse rollout history deployment/api
kubectl -n gatepulse rollout undo deployment/api

# Database outage: API pods become NotReady (503) but are NOT restarted (RESTARTS stays 0)
kubectl -n gatepulse scale statefulset postgres --replicas=0; sleep 45
kubectl -n gatepulse get pods; curl -s -o /dev/null -w "%{http_code}\n" http://localhost/healthz
kubectl -n gatepulse scale statefulset postgres --replicas=1

# NetworkPolicy: a random pod cannot reach Postgres
kubectl -n gatepulse run np-test --rm -i --restart=Never --image=busybox:1.36 \
  --overrides='{"spec":{"securityContext":{"runAsNonRoot":true,"runAsUser":1000,"seccompProfile":{"type":"RuntimeDefault"}},"containers":[{"name":"np-test","image":"busybox:1.36","command":["sh","-c","nc -z -w 3 postgres 5432 && echo OPEN || echo BLOCKED"],"securityContext":{"allowPrivilegeEscalation":false,"capabilities":{"drop":["ALL"]}}}]}}'
# You should see: BLOCKED

# Autoscaling: watch the HPA while k6 runs from another terminal
kubectl -n gatepulse get hpa api -w
```

Backup on k3s: `./deploy/k8s-backup.sh`.

---

## Part C - Every session, GitHub deploys, troubleshooting

### C1. Each new Learner Lab session

The instance stops when the session ends. Disks keep everything; **the public IP changes**.

1. Start the lab and the instance, copy the new IP, `ssh` in.
2. DuckDNS: run the `curl "https://www.duckdns.org/update?..."` command from A4 again.
3. Compose: `cd ~/gatepulse && docker compose -f docker-compose.yml -f docker-compose.observability.yml up -d`
   (the deployed image is remembered in `.env`). k3s starts by itself.
4. `./deploy/check.sh`
5. GitHub -> Settings -> Secrets -> update `DEPLOY_HOST` (new IP).

### C2. Deploy from GitHub (Actions -> deploy -> Run workflow)

One-time setup on the server - a key used **only** by GitHub Actions:

```bash
ssh-keygen -t ed25519 -N "" -f /tmp/gp_deploy -C gatepulse-deploy
cat /tmp/gp_deploy.pub >> ~/.ssh/authorized_keys
gh secret set DEPLOY_SSH_KEY -R geekksv/gatepulse < /tmp/gp_deploy
shred -u /tmp/gp_deploy /tmp/gp_deploy.pub
printf '%s' "<PUBLIC-IP>" | gh secret set DEPLOY_HOST -R geekksv/gatepulse
ssh-keyscan <PUBLIC-IP> | gh secret set DEPLOY_KNOWN_HOSTS -R geekksv/gatepulse
```

Then Actions -> **deploy** -> Run workflow -> tag `sha-xxxxxxx`, target `compose` or `k3s`.

### C3. Troubleshooting

| Symptom | Cause | Fix |
|---|---|---|
| `PermissionError: /run/secrets/...` in API logs | secret files are `chmod 600` | `chmod 644 secrets/*`, then `docker compose up -d` |
| `self-signed certificate` / no padlock | Let's Encrypt not done yet, DNS not pointing here, port 80 closed, or ACME_EMAIL is an example.com address | wait 1 min; `docker compose logs traefik \| grep -i acme`; check DuckDNS IP and security group |
| Grafana keeps restarting | Telegram token/chat ID missing in `.env` | fill them in (A6), `docker compose ... up -d` |
| `permission denied ... docker.sock` | you did not log in again after `usermod` | `exit` and ssh in again |
| k3s Traefik pod `Pending` / port in use | Compose Traefik still running on 80/443 | `docker compose ... down` |
| `postgres-0` CrashLoopBackOff on k3s | volume created by an old manifest | `kubectl -n gatepulse delete sts postgres; kubectl -n gatepulse delete pvc pgdata-postgres-0` and deploy again (data is lost - restore a backup) |
| deploy workflow: `Permission denied (publickey)` | `DEPLOY_SSH_KEY` is from an old instance | redo C2 |
| deploy workflow: "server offline" | lab stopped or IP changed | start the lab, update `DEPLOY_HOST` |

### C4. Finished for good

```bash
docker compose -f docker-compose.yml -f docker-compose.observability.yml down -v   # Compose: delete containers + data
sudo /usr/local/bin/k3s-uninstall.sh                                                # k3s
```

Then terminate the instance in the EC2 console.
