import json
from collections.abc import Sequence

import httpx
import pytest
from fastapi import FastAPI

from tasks_api.cache import CacheService, CacheUnavailableError
from tasks_api.config import RedisSettings
from tasks_api.models import Task
from tasks_api.routes import get_cache
from tests.conftest import FakeRepository


class FakeCache(CacheService):
    def __init__(self, should_fail: bool = False) -> None:
        settings = RedisSettings(
            host="localhost",
            port=6379,
            password=None,
            ttl_seconds=60,
            timeout=0.5,
            enabled=True,
        )
        super().__init__(settings, metrics=None)
        self.storage: dict[str, str] = {}
        self.should_fail = should_fail
        self.is_connected = True

    @property
    def is_enabled(self) -> bool:
        return True

    async def get_task(self, task_id: int) -> Task | None:
        if self.should_fail:
            raise CacheUnavailableError("Redis is down")
        raw = self.storage.get(f"task:{task_id}")
        return Task.model_validate_json(raw) if raw else None

    async def set_task(self, task: Task) -> None:
        if self.should_fail:
            return
        self.storage[f"task:{task.id}"] = task.model_dump_json()

    async def get_tasks_list(self, limit: int, offset: int) -> list[Task] | None:
        if self.should_fail:
            raise CacheUnavailableError("Redis is down")
        raw = self.storage.get(f"tasks:list:{limit}:{offset}")
        if not raw:
            return None
        return [Task.model_validate(item) for item in json.loads(raw)]

    async def set_tasks_list(self, limit: int, offset: int, tasks: Sequence[Task]) -> None:
        if self.should_fail:
            return
        self.storage[f"tasks:list:{limit}:{offset}"] = json.dumps(
            [task.model_dump(mode="json") for task in tasks]
        )

    async def invalidate(self, task_id: int | None = None) -> None:
        if self.should_fail:
            return
        if task_id is not None:
            self.storage.pop(f"task:{task_id}", None)
        keys_to_del = [k for k in self.storage if k.startswith("tasks:list:")]
        for k in keys_to_del:
            self.storage.pop(k, None)


@pytest.fixture
def fake_cache() -> FakeCache:
    return FakeCache()


async def test_cache_miss_then_hit(
    app: FastAPI, client: httpx.AsyncClient, repository: FakeRepository, fake_cache: FakeCache
) -> None:
    app.dependency_overrides[get_cache] = lambda: fake_cache
    task = await repository.create_task("Test Cache")

    # 1. First request -> MISS
    resp1 = await client.get(f"/tasks/{task.id}")
    assert resp1.status_code == 200
    assert resp1.headers["X-Cache"] == "MISS"
    assert resp1.json()["title"] == "Test Cache"

    # 2. Second request -> HIT
    resp2 = await client.get(f"/tasks/{task.id}")
    assert resp2.status_code == 200
    assert resp2.headers["X-Cache"] == "HIT"
    assert resp2.json()["title"] == "Test Cache"


async def test_tasks_list_cache_miss_then_hit(
    app: FastAPI, client: httpx.AsyncClient, repository: FakeRepository, fake_cache: FakeCache
) -> None:
    app.dependency_overrides[get_cache] = lambda: fake_cache
    await repository.create_task("Task 1")

    # 1. First request -> MISS
    resp1 = await client.get("/tasks")
    assert resp1.status_code == 200
    assert resp1.headers["X-Cache"] == "MISS"
    assert len(resp1.json()) == 1

    # 2. Second request -> HIT
    resp2 = await client.get("/tasks")
    assert resp2.status_code == 200
    assert resp2.headers["X-Cache"] == "HIT"
    assert len(resp2.json()) == 1


async def test_cache_invalidation_on_create(
    app: FastAPI, client: httpx.AsyncClient, repository: FakeRepository, fake_cache: FakeCache
) -> None:
    app.dependency_overrides[get_cache] = lambda: fake_cache
    await repository.create_task("Initial Task")

    # Warm cache
    r1 = await client.get("/tasks")
    assert r1.headers["X-Cache"] == "MISS"
    r2 = await client.get("/tasks")
    assert r2.headers["X-Cache"] == "HIT"

    # Create new task -> should invalidate list cache
    create_resp = await client.post("/tasks", json={"title": "New Task"})
    assert create_resp.status_code == 201

    # Next list request must be MISS with updated tasks
    r3 = await client.get("/tasks")
    assert r3.headers["X-Cache"] == "MISS"
    assert len(r3.json()) == 2


async def test_graceful_fallback_when_cache_fails(
    app: FastAPI, client: httpx.AsyncClient, repository: FakeRepository
) -> None:
    failing_cache = FakeCache(should_fail=True)
    app.dependency_overrides[get_cache] = lambda: failing_cache
    task = await repository.create_task("Fallback Task")

    # Single task endpoint
    response = await client.get(f"/tasks/{task.id}")
    assert response.status_code == 200
    assert response.headers["X-Cache"] == "BYPASS"
    assert response.json()["title"] == "Fallback Task"

    # Tasks list endpoint
    list_response = await client.get("/tasks")
    assert list_response.status_code == 200
    assert list_response.headers["X-Cache"] == "BYPASS"
    assert len(list_response.json()) == 1
