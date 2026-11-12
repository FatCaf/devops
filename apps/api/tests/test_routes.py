import httpx
import pytest

from tasks_api.models import TITLE_MAX_LENGTH
from tasks_api.repository import ReadSource
from tests.conftest import FakeReadiness, FakeRepository


async def test_healthz_does_not_touch_database(
    client: httpx.AsyncClient, repository: FakeRepository, readiness: FakeReadiness
) -> None:
    repository.unavailable = True
    readiness.ready = False

    response = await client.get("/healthz")

    assert response.status_code == 200
    assert response.json() == {"status": "ok"}


async def test_readyz_ok_when_database_reachable(client: httpx.AsyncClient) -> None:
    response = await client.get("/readyz")

    assert response.status_code == 200
    assert response.json() == {"status": "ready"}


async def test_readyz_503_when_database_unreachable(
    client: httpx.AsyncClient, readiness: FakeReadiness
) -> None:
    readiness.ready = False

    response = await client.get("/readyz")

    assert response.status_code == 503
    assert response.json() == {"status": "unavailable"}


async def test_create_task_returns_201_with_location(client: httpx.AsyncClient) -> None:
    response = await client.post("/tasks", json={"title": "  write runbook  "})

    assert response.status_code == 201
    body = response.json()
    assert body["title"] == "write runbook"
    assert response.headers["location"] == f"/tasks/{body['id']}"


@pytest.mark.parametrize(
    "payload",
    [
        {"title": ""},
        {"title": "   "},
        {"title": "x" * (TITLE_MAX_LENGTH + 1)},
        {},
        {"title": "ok", "unexpected": True},
    ],
    ids=["empty", "whitespace", "oversized", "missing", "extra-field"],
)
async def test_create_task_rejects_invalid_payload(
    client: httpx.AsyncClient, payload: dict[str, object]
) -> None:
    response = await client.post("/tasks", json=payload)

    assert response.status_code == 422


async def test_create_task_accepts_max_length_title(client: httpx.AsyncClient) -> None:
    response = await client.post("/tasks", json={"title": "x" * TITLE_MAX_LENGTH})

    assert response.status_code == 201


async def test_list_tasks_newest_first_from_replica_by_default(
    client: httpx.AsyncClient, repository: FakeRepository
) -> None:
    await client.post("/tasks", json={"title": "first"})
    await client.post("/tasks", json={"title": "second"})

    response = await client.get("/tasks")

    assert response.status_code == 200
    assert [task["title"] for task in response.json()] == ["second", "first"]
    assert repository.read_sources == [ReadSource.REPLICA]


async def test_list_tasks_reads_primary_on_request(
    client: httpx.AsyncClient, repository: FakeRepository
) -> None:
    response = await client.get("/tasks", params={"primary": "true"})

    assert response.status_code == 200
    assert repository.read_sources == [ReadSource.PRIMARY]


async def test_list_tasks_paginates(client: httpx.AsyncClient) -> None:
    for title in ("a", "b", "c"):
        await client.post("/tasks", json={"title": title})

    response = await client.get("/tasks", params={"limit": 1, "offset": 1})

    assert [task["title"] for task in response.json()] == ["b"]


@pytest.mark.parametrize("params", [{"limit": 0}, {"limit": 101}, {"offset": -1}])
async def test_list_tasks_rejects_bad_pagination(
    client: httpx.AsyncClient, params: dict[str, int]
) -> None:
    response = await client.get("/tasks", params=params)

    assert response.status_code == 422


async def test_get_task_found(client: httpx.AsyncClient, repository: FakeRepository) -> None:
    created = (await client.post("/tasks", json={"title": "check backups"})).json()

    response = await client.get(f"/tasks/{created['id']}", params={"primary": "true"})

    assert response.status_code == 200
    assert response.json() == created
    assert repository.read_sources == [ReadSource.PRIMARY]


async def test_get_task_missing_returns_404(client: httpx.AsyncClient) -> None:
    response = await client.get("/tasks/999")

    assert response.status_code == 404


@pytest.mark.parametrize("task_id", ["0", "abc", str(2**63)])
async def test_get_task_rejects_invalid_id(client: httpx.AsyncClient, task_id: str) -> None:
    response = await client.get(f"/tasks/{task_id}")

    assert response.status_code == 422


async def test_delete_task_then_404(client: httpx.AsyncClient) -> None:
    created = (await client.post("/tasks", json={"title": "temporary"})).json()

    first = await client.delete(f"/tasks/{created['id']}")
    second = await client.delete(f"/tasks/{created['id']}")

    assert first.status_code == 204
    assert first.content == b""
    assert second.status_code == 404


@pytest.mark.parametrize(
    ("method", "path", "body"),
    [
        ("GET", "/tasks", None),
        ("GET", "/tasks/1", None),
        ("POST", "/tasks", {"title": "x"}),
        ("DELETE", "/tasks/1", None),
    ],
)
async def test_database_unavailable_maps_to_503(
    client: httpx.AsyncClient,
    repository: FakeRepository,
    method: str,
    path: str,
    body: dict[str, str] | None,
) -> None:
    repository.unavailable = True

    response = await client.request(method, path, json=body)

    assert response.status_code == 503
    assert response.headers["retry-after"] == "1"
    assert response.json() == {"detail": "database unavailable"}
