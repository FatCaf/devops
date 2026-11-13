import os
from collections.abc import AsyncIterator

import httpx
import pytest

from tasks_api.main import create_app

REQUIRED_ENV = ("DB_RW_HOST", "DB_NAME")
CREDENTIAL_ENV = (("DB_USER", "DB_USER_FILE"), ("DB_PASSWORD", "DB_PASSWORD_FILE"))


def database_configured() -> bool:
    has_required = all(os.environ.get(name) for name in REQUIRED_ENV)
    has_credentials = all(
        os.environ.get(value) or os.environ.get(file) for value, file in CREDENTIAL_ENV
    )
    return has_required and has_credentials


pytestmark = [
    pytest.mark.integration,
    pytest.mark.skipif(not database_configured(), reason="PostgreSQL env (DB_*) is not set"),
]


@pytest.fixture
async def live_client() -> AsyncIterator[httpx.AsyncClient]:
    app = create_app()
    async with app.router.lifespan_context(app):
        transport = httpx.ASGITransport(app=app)
        async with httpx.AsyncClient(transport=transport, base_url="http://testserver") as http:
            yield http


async def test_task_lifecycle_against_real_database(live_client: httpx.AsyncClient) -> None:
    ready = await live_client.get("/readyz")
    assert ready.status_code == 200

    created = await live_client.post("/tasks", json={"title": "integration test task"})
    assert created.status_code == 201
    task_id = created.json()["id"]

    fetched = await live_client.get(f"/tasks/{task_id}", params={"primary": "true"})
    assert fetched.json()["title"] == "integration test task"

    listed = await live_client.get("/tasks", params={"primary": "true", "limit": 100})
    assert task_id in [task["id"] for task in listed.json()]

    deleted = await live_client.delete(f"/tasks/{task_id}")
    assert deleted.status_code == 204
