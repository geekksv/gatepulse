import hashlib
import json
import logging
import os
import time
import uuid

import psycopg
import redis
from fastapi import FastAPI, Header, HTTPException, Request, Response
from prometheus_client import CONTENT_TYPE_LATEST, Counter, Histogram, generate_latest
from security import verify_signature


def read_secret(name: str) -> str:
    with open(f"/run/secrets/{name}") as f:
        return f.read().strip()


WEBHOOK_SECRET = read_secret("webhook_secret").encode()
DB_URL = f"postgresql://gp:{read_secret('db_password')}@postgres:5432/gatepulse"
r = redis.Redis(host="redis", port=6379)

REQS = Counter("http_requests_total", "Total HTTP requests", ["path", "status"])
LAT = Histogram("http_request_duration_seconds", "HTTP request latency", ["path"])

log = logging.getLogger("gp")
logging.basicConfig(level=logging.INFO, format="%(message)s")

app = FastAPI()


@app.middleware("http")
async def observe(request: Request, call_next):
    start = time.time()
    rid = request.headers.get("x-request-id", str(uuid.uuid4()))
    status_code = 500
    try:
        resp = await call_next(request)
        status_code = resp.status_code
        return resp
    finally:
        dur = time.time() - start
        REQS.labels(request.url.path, status_code).inc()
        LAT.labels(request.url.path).observe(dur)
        log.info(json.dumps({
            "ts": time.time(),
            "level": "error" if status_code >= 500 else "info",
            "request_id": rid,
            "path": request.url.path,
            "status_code": status_code,
            "latency_ms": round(dur * 1000, 1),
        }))


@app.post("/v1/events", status_code=201)
async def events(
    request: Request,
    response: Response,
    x_hub_signature_256: str | None = Header(None),
    x_github_delivery: str | None = Header(None),
):
    body = await request.body()
    if not verify_signature(WEBHOOK_SECRET, body, x_hub_signature_256):
        raise HTTPException(status_code=401, detail="bad signature")

    sender = request.client.host if request.client else "unknown"
    key = f"rl:{sender}:{int(time.time() // 60)}"
    if r.incr(key) > 120:
        raise HTTPException(status_code=429, detail="rate limited")
    r.expire(key, 120)

    event_id = x_github_delivery or hashlib.sha256(body).hexdigest()
    with psycopg.connect(DB_URL) as conn:
        cur = conn.execute(
            "INSERT INTO events (event_id, payload) VALUES (%s, %s) "
            "ON CONFLICT (event_id) DO NOTHING",
            (event_id, body.decode()),
        )
        if cur.rowcount == 0:
            response.status_code = 200
            return {"id": event_id, "duplicate": True}

    return {"id": event_id, "duplicate": False}


@app.get("/healthz")
def healthz():
    with psycopg.connect(DB_URL, connect_timeout=2) as conn:
        conn.execute("SELECT 1")
    r.ping()
    return {"status": "ok", "version": os.getenv("APP_VERSION", "dev")}


@app.get("/metrics")
def metrics():
    return Response(generate_latest(), media_type=CONTENT_TYPE_LATEST)
