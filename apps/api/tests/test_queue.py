import httpx
import pytest
from fastapi import FastAPI

from tasks_api.queue import RabbitMQPublisher
from tasks_api.routes import get_publisher
from tests.conftest import FakeRepository


class FakePublisher(RabbitMQPublisher):
    def __init__(self) -> None:
        self.published: list[tuple[int, str]] = []

    @property
    def is_enabled(self) -> bool:
        return True

    async def open(self) -> None:
        pass

    async def close(self) -> None:
        pass

    async def publish_task(self, task_id: int, title: str) -> bool:
        self.published.append((task_id, title))
        return True


@pytest.fixture
def fake_publisher() -> FakePublisher:
    return FakePublisher()


async def test_health_endpoint(client: httpx.AsyncClient) -> None:
    response = await client.get("/health")
    assert response.status_code == 200
    assert response.json() == {"status": "ok"}


async def test_task_creation_publishes_to_queue(
    app: FastAPI,
    client: httpx.AsyncClient,
    repository: FakeRepository,
    fake_publisher: FakePublisher,
) -> None:
    app.dependency_overrides[get_publisher] = lambda: fake_publisher

    response = await client.post("/tasks", json={"title": "Async Task"})
    assert response.status_code == 201
    data = response.json()
    assert data["title"] == "Async Task"
    assert data["status"] == "pending"

    # Verify message was published
    assert len(fake_publisher.published) == 1
    task_id, title = fake_publisher.published[0]
    assert task_id == data["id"]
    assert title == "Async Task"


async def test_task_status_lifecycle(repository: FakeRepository) -> None:
    task = await repository.create_task("Worker Task")
    assert task.status == "pending"

    in_prog = await repository.update_task_status(task.id, "in_progress")
    assert in_prog is not None
    assert in_prog.status == "in_progress"

    completed = await repository.update_task_status(task.id, "completed")
    assert completed is not None
    assert completed.status == "completed"
