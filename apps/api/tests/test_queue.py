import json

import httpx
import pytest
from fastapi import FastAPI

from tasks_api import queue as queue_module
from tasks_api.config import Credential, RabbitMQSettings
from tasks_api.queue import (
    RabbitMQPublisher,
    build_task_message,
    decode_task_id,
    task_queue_arguments,
)
from tasks_api.routes import get_publisher

RABBITMQ_SETTINGS = RabbitMQSettings(
    host="rabbitmq.invalid",
    port=5672,
    user=Credential("RABBITMQ_USER", "guest", None),
    password=Credential("RABBITMQ_PASSWORD", "guest", None),
    queue_name="tasks.work",
    timeout=0.1,
    delivery_limit=5,
    reconnect_backoff=10.0,
    enabled=True,
)


class FakePublisher(RabbitMQPublisher):
    def __init__(self) -> None:
        self.published: list[int] = []

    @property
    def is_enabled(self) -> bool:
        return True

    async def open(self) -> None:
        return None

    async def close(self) -> None:
        return None

    async def publish_task(self, task_id: int) -> bool:
        self.published.append(task_id)
        return True


class ManualClock:
    def __init__(self) -> None:
        self.now = 1000.0

    def __call__(self) -> float:
        return self.now


@pytest.fixture
def fake_publisher() -> FakePublisher:
    return FakePublisher()


async def test_health_endpoint(client: httpx.AsyncClient) -> None:
    response = await client.get("/health")
    assert response.status_code == 200
    assert response.json() == {"status": "ok"}


async def test_task_creation_publishes_only_the_task_id(
    app: FastAPI, client: httpx.AsyncClient, fake_publisher: FakePublisher
) -> None:
    app.dependency_overrides[get_publisher] = lambda: fake_publisher

    response = await client.post("/tasks", json={"title": "Async Task"})

    assert response.status_code == 201
    assert response.json()["status"] == "pending"
    assert fake_publisher.published == [response.json()["id"]]


def test_message_body_carries_only_task_id() -> None:
    message = build_task_message(42)

    assert json.loads(message.body) == {"task_id": 42}
    assert message.delivery_mode == queue_module.aio_pika.DeliveryMode.PERSISTENT


@pytest.mark.parametrize(
    "body",
    [b"not json", b"[]", b'{"title": "x"}', b'{"task_id": "abc"}', b'{"task_id": 0}', b"\xff"],
)
def test_malformed_bodies_decode_to_none(body: bytes) -> None:
    assert decode_task_id(body) is None


def test_valid_body_decodes_task_id() -> None:
    assert decode_task_id(b'{"task_id": 7}') == 7


def test_queue_arguments_bound_redelivery_and_dead_letter() -> None:
    arguments = task_queue_arguments(RABBITMQ_SETTINGS)

    assert arguments == {
        "x-queue-type": "quorum",
        "x-delivery-limit": 5,
        "x-dead-letter-exchange": "tasks.work.dlx",
        "x-dead-letter-routing-key": "tasks.work.dlq",
    }


async def test_publisher_backs_off_after_connection_failure(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    attempts: list[str] = []

    async def refuse_connection(url: str, **_: object) -> None:
        attempts.append(url)
        raise ConnectionRefusedError("broker down")

    monkeypatch.setattr(queue_module.aio_pika, "connect_robust", refuse_connection)
    clock = ManualClock()
    publisher = RabbitMQPublisher(RABBITMQ_SETTINGS, clock=clock)

    first = await publisher.publish_task(1)
    second = await publisher.publish_task(2)
    clock.now += RABBITMQ_SETTINGS.reconnect_backoff + 1
    third = await publisher.publish_task(3)

    assert (first, second, third) == (False, False, False)
    assert len(attempts) == 2
