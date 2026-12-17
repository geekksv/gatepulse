import hashlib
import json
import logging
import os
import time
import uuid
from contextlib import asynccontextmanager

import redis.asyncio as aioredis
from fastapi import FastAPI, Header, HTTPException, Request, Response
from prometheus_client import CONTENT_TYPE_LATEST, Counter, Histogram, generate_latest
from psycopg_pool import AsyncConnectionPool

from security import verify_signature

RATE_LIMIT_PER_MIN = int(os.getenv("RATE_LIMIT_PER_MIN", "120"))
DB_HOST = os.getenv("DB_HOST", "postgres")
REDIS_HOST = os.getenv("REDIS_HOST", "redis")


def read_secret(name: str) -> str:
    with open(f"/run/secrets/{name}") as f:
        return f.read().strip()


REQS = Counter("http_requests_total", "Total HTTP requests", ["path", "status"])
LAT = Histogram("http_request_duration_seconds", "HTTP request latency", ["path"])

log = logging.getLogger("gp")
logging.basicConfig(level=logging.INFO, format="%(message)s")


@asynccontextmanager
async def lifespan(app: FastAPI):
    # One connection pool per process instead of a new DB connection per request.
    app.state.secret = read_secret("webhook_secret").encode()
    dsn = f"postgresql://gp:{read_secret('db_password')}@{DB_HOST}:5432/gatepulse"
    app.state.pool = AsyncConnectionPool(dsn, min_size=1, max_size=10, open=False, timeout=3,
                                         kwargs={"connect_timeout": 2})
    await app.state.pool.open()
    app.state.redis = aioredis.Redis(host=REDIS_HOST, port=6379, socket_timeout=2)
    yield
    await app.state.pool.close()
    await app.state.redis.aclose()


app = FastAPI(lifespan=lifespan)


@app.middleware("http")
async def observe(request: Request, call_next):
    start = time.perf_counter()
    rid = request.headers.get("x-request-id", str(uuid.uuid4()))
    status_code = 500
    try:
        resp = await call_next(request)
        status_code = resp.status_code
        return resp
    finally:
        dur = time.perf_counter() - start
        # Use the route template (e.g. /v1/events), never the raw URL, so random paths
        # cannot create unlimited Prometheus time series.
        route = request.scope.get("route")
        path = getattr(route, "path", "unmatched")
        REQS.labels(path, status_code).inc()
        LAT.labels(path).observe(dur)
        log.info(json.dumps({
            "ts": time.time(),
            "level": "error" if status_code >= 500 else "info",
            "request_id": rid,
            "client_ip": request.client.host if request.client else None,
            "path": path,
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
    if not verify_signature(request.app.state.secret, body, x_hub_signature_256):
        raise HTTPException(status_code=401, detail="bad signature")

    # request.client is the real sender: uvicorn runs with --proxy-headers and reads
    # X-Forwarded-For set by Traefik (otherwise every sender would share Traefik's IP).
    sender = request.client.host if request.client else "unknown"
    key = f"rl:{sender}:{int(time.time() // 60)}"
    r = request.app.state.redis
    count = await r.incr(key)
    if count == 1:
        await r.expire(key, 120)
    if count > RATE_LIMIT_PER_MIN:
        raise HTTPException(status_code=429, detail="rate limited")

    try:
        json.loads(body)
    except (UnicodeDecodeError, json.JSONDecodeError):
        raise HTTPException(status_code=400, detail="body must be valid JSON")

    event_id = x_github_delivery or hashlib.sha256(body).hexdigest()
    async with request.app.state.pool.connection() as conn:
        cur = await conn.execute(
            "INSERT INTO events (event_id, payload) VALUES (%s, %s) "
            "ON CONFLICT (event_id) DO NOTHING",
            (event_id, body.decode()),
        )
        if cur.rowcount == 0:
            response.status_code = 200
            return {"id": event_id, "duplicate": True}

    return {"id": event_id, "duplicate": False}


@app.get("/livez")
async def livez():
    # Liveness: only "is this process alive?". Never checks the DB, so a database
    # outage does not make Kubernetes restart every API pod.
    return {"status": "alive"}


@app.get("/healthz")
async def healthz(request: Request):
    # Readiness: can this replica do real work (DB + Redis reachable)?
    async with request.app.state.pool.connection() as conn:
        await conn.execute("SELECT 1")
    await request.app.state.redis.ping()
    return {"status": "ok", "version": os.getenv("APP_VERSION", "dev")}


@app.get("/metrics")
def metrics():
    return Response(generate_latest(), media_type=CONTENT_TYPE_LATEST)
