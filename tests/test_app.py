"""API tests with in-memory fakes for Postgres and Redis (no real services needed)."""
import sys
from contextlib import asynccontextmanager
from pathlib import Path

import pytest
from fastapi.testclient import TestClient

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "app"))

import main  # noqa: E402
from security import compute_signature  # noqa: E402

SECRET = b"test-secret"


class FakeRedis:
    def __init__(self):
        self.data = {}

    async def incr(self, key):
        self.data[key] = self.data.get(key, 0) + 1
        return self.data[key]

    async def expire(self, key, seconds):
        return True

    async def ping(self):
        return True


class FakeCursor:
    def __init__(self, rowcount):
        self.rowcount = rowcount


class FakeConn:
    def __init__(self, store):
        self.store = store

    async def execute(self, sql, params=None):
        if sql.startswith("INSERT"):
            event_id = params[0]
            if event_id in self.store:
                return FakeCursor(0)
            self.store[event_id] = params[1]
            return FakeCursor(1)
        return FakeCursor(1)


class FakePool:
    def __init__(self):
        self.store = {}

    @asynccontextmanager
    async def connection(self):
        yield FakeConn(self.store)


@pytest.fixture
def client(monkeypatch):
    monkeypatch.setattr(main, "RATE_LIMIT_PER_MIN", 3)
    main.app.state.secret = SECRET
    main.app.state.pool = FakePool()
    main.app.state.redis = FakeRedis()
    # Not using "with TestClient(...)" on purpose: that would run the real lifespan.
    return TestClient(main.app)


def post(client, body, delivery="d-1", secret=SECRET):
    return client.post("/v1/events", content=body, headers={
        "X-Hub-Signature-256": compute_signature(secret, body),
        "X-GitHub-Delivery": delivery,
        "Content-Type": "application/json",
    })


def test_new_event_201_then_duplicate_200(client):
    body = b'{"action": "push"}'
    first = post(client, body)
    assert first.status_code == 201
    assert first.json() == {"id": "d-1", "duplicate": False}
    second = post(client, body)
    assert second.status_code == 200
    assert second.json()["duplicate"] is True


def test_bad_signature_401(client):
    r = post(client, b'{"a": 1}', secret=b"wrong")
    assert r.status_code == 401


def test_invalid_json_400(client):
    r = post(client, b"not json at all")
    assert r.status_code == 400


def test_rate_limit_429(client):
    codes = [post(client, b'{"n": %d}' % i, delivery=f"id-{i}").status_code for i in range(5)]
    assert codes[:3] == [201, 201, 201]
    assert codes[3:] == [429, 429]


def test_livez_never_touches_db(client):
    main.app.state.pool = None  # would crash if /livez used the DB
    assert client.get("/livez").status_code == 200


def test_healthz_ok(client):
    r = client.get("/healthz")
    assert r.status_code == 200
    assert r.json()["status"] == "ok"


def test_metrics_use_route_template_not_raw_path(client):
    client.get("/random-path-123")
    text = client.get("/metrics").text
    assert 'path="unmatched"' in text
    assert "random-path-123" not in text
