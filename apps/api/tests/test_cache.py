import httpx
import pytest
from fastapi import FastAPI
from prometheus_client import CollectorRegistry

from tasks_api.cache import CacheService, list_key, task_key
from tasks_api.config import RedisSettings
from tasks_api.metrics import CacheMetrics
from tasks_api.repository import ReadSource
from tasks_api.routes import get_cache
from tests.conftest import FIXED_TIME, FakeRepository
from tests.fake_redis import FakeRedis

REDIS_SETTINGS = RedisSettings(
    host="localhost",
    port=6379,
    password=None,
    ttl_seconds=60,
    timeout=0.5,
    enabled=True,
)


def build_cache(client: FakeRedis, metrics: CacheMetrics | None = None) -> CacheService:
    return CacheService(REDIS_SETTINGS, metrics=metrics, client=client)


@pytest.fixture
def redis_client() -> FakeRedis:
    return FakeRedis()


@pytest.fixture
def cache(app: FastAPI, redis_client: FakeRedis) -> CacheService:
    service = build_cache(redis_client)
    app.dependency_overrides[get_cache] = lambda: service
    return service


@pytest.mark.usefixtures("cache")
async def test_cache_miss_then_hit(client: httpx.AsyncClient, repository: FakeRepository) -> None:
    task = await repository.create_task("Test Cache")

    first = await client.get(f"/tasks/{task.id}")
    second = await client.get(f"/tasks/{task.id}")

    assert first.status_code == 200
    assert first.headers["X-Cache"] == "MISS"
    assert second.headers["X-Cache"] == "HIT"
    assert second.json()["title"] == "Test Cache"


@pytest.mark.usefixtures("cache")
async def test_tasks_list_cache_miss_then_hit(
    client: httpx.AsyncClient, repository: FakeRepository
) -> None:
    await repository.create_task("Task 1")

    first = await client.get("/tasks")
    second = await client.get("/tasks")

    assert first.headers["X-Cache"] == "MISS"
    assert second.headers["X-Cache"] == "HIT"
    assert len(second.json()) == 1


@pytest.mark.usefixtures("cache")
async def test_cache_miss_reads_primary_to_avoid_caching_replica_lag(
    client: httpx.AsyncClient, repository: FakeRepository
) -> None:
    task = await repository.create_task("Fresh")

    await client.get(f"/tasks/{task.id}")
    await client.get("/tasks")

    assert repository.read_sources == [ReadSource.PRIMARY, ReadSource.PRIMARY]


@pytest.mark.usefixtures("cache")
async def test_cache_invalidation_on_create(
    client: httpx.AsyncClient, repository: FakeRepository
) -> None:
    await repository.create_task("Initial Task")
    await client.get("/tasks")
    assert (await client.get("/tasks")).headers["X-Cache"] == "HIT"

    create_response = await client.post("/tasks", json={"title": "New Task"})
    after_create = await client.get("/tasks")

    assert create_response.status_code == 201
    assert after_create.headers["X-Cache"] == "MISS"
    assert len(after_create.json()) == 2


async def test_graceful_fallback_when_cache_fails(
    app: FastAPI, client: httpx.AsyncClient, repository: FakeRepository
) -> None:
    failing_cache = build_cache(FakeRedis(failing=True))
    app.dependency_overrides[get_cache] = lambda: failing_cache
    task = await repository.create_task("Fallback Task")

    response = await client.get(f"/tasks/{task.id}")
    list_response = await client.get("/tasks")

    assert response.status_code == 200
    assert response.headers["X-Cache"] == "BYPASS"
    assert list_response.headers["X-Cache"] == "BYPASS"
    assert len(list_response.json()) == 1


@pytest.mark.parametrize("corrupt_value", ["not-json", '{"generation": "0", "data": {}}', "[]"])
async def test_corrupt_task_entry_is_a_miss_and_is_evicted(
    client: httpx.AsyncClient,
    repository: FakeRepository,
    redis_client: FakeRedis,
    cache: CacheService,
    corrupt_value: str,
) -> None:
    task = await repository.create_task("Survives corruption")
    redis_client.storage[task_key(task.id)] = corrupt_value

    response = await client.get(f"/tasks/{task.id}")

    assert response.status_code == 200
    assert response.headers["X-Cache"] == "MISS"
    assert response.json()["title"] == "Survives corruption"
    assert (await cache.get_task(task.id)).value is not None


async def test_corrupt_list_entry_is_a_miss(
    client: httpx.AsyncClient,
    repository: FakeRepository,
    redis_client: FakeRedis,
    cache: CacheService,
) -> None:
    await repository.create_task("Listed")
    redis_client.storage[list_key(50, 0)] = "{broken"

    response = await client.get("/tasks")

    assert response.status_code == 200
    assert response.headers["X-Cache"] == "MISS"
    assert len(response.json()) == 1


async def test_corrupt_entry_records_error_metric(redis_client: FakeRedis) -> None:
    registry = CollectorRegistry()
    cache = build_cache(redis_client, CacheMetrics(registry))
    redis_client.storage[task_key(7)] = "not-json"

    lookup = await cache.get_task(7)

    assert lookup.value is None
    assert task_key(7) not in redis_client.storage
    assert registry.get_sample_value("redis_cache_errors_total", {"operation": "decode"}) == 1.0


async def test_stale_write_after_invalidation_is_never_served(redis_client: FakeRedis) -> None:
    cache = build_cache(redis_client)
    repository = FakeRepository()
    task = await repository.create_task("About to be deleted")

    lookup = await cache.get_task(task.id)
    await cache.invalidate(task_id=task.id)
    await cache.set_task(task, lookup.generation)

    assert (await cache.get_task(task.id)).value is None


async def test_stale_list_write_after_invalidation_is_never_served(
    redis_client: FakeRedis,
) -> None:
    cache = build_cache(redis_client)
    repository = FakeRepository()
    tasks = [await repository.create_task("old")]

    lookup = await cache.get_tasks_list(limit=50, offset=0)
    await cache.invalidate()
    await cache.set_tasks_list(limit=50, offset=0, tasks=tasks, generation=lookup.generation)

    assert (await cache.get_tasks_list(limit=50, offset=0)).value is None


async def test_invalidate_keeps_generation_keys(redis_client: FakeRedis) -> None:
    cache = build_cache(redis_client)

    await cache.invalidate(task_id=3)
    await cache.invalidate(task_id=3)

    generations = {key: value for key, value in redis_client.storage.items() if "generation" in key}
    assert set(generations.values()) == {"2"}
    assert all(redis_client.expirations[key] > 0 for key in generations)


async def test_fresh_write_is_served(redis_client: FakeRedis) -> None:
    cache = build_cache(redis_client)
    repository = FakeRepository()
    task = await repository.create_task("Fresh")
    await cache.invalidate(task_id=task.id)

    lookup = await cache.get_task(task.id)
    await cache.set_task(task, lookup.generation)

    cached = (await cache.get_task(task.id)).value
    assert cached is not None
    assert cached.created_at == FIXED_TIME
