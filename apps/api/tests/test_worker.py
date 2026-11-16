import asyncio
import logging
from collections.abc import Sequence
from dataclasses import dataclass, field

import pytest
from aio_pika import Message

from tasks_api.models import Task
from tasks_api.repository import DatabaseUnavailableError
from tasks_api.worker import (
    InFlightTracker,
    Outcome,
    StalePendingSweeper,
    TaskProcessor,
    TaskWorker,
    attempt_of,
    run_worker,
    settle,
)
from tests.conftest import FakeRepository

WORKER_ENV = {
    "DB_RW_HOST": "pg-rw",
    "DB_NAME": "tasks_db",
    "DB_USER": "tasks_app",
    "DB_PASSWORD": "secret",
    "RABBITMQ_HOST": "rabbitmq",
    "RABBITMQ_USER": "user",
    "RABBITMQ_PASSWORD": "pass",
}


@dataclass
class RecordingCache:
    invalidated: list[int | None] = field(default_factory=list)

    async def invalidate(self, task_id: int | None = None) -> None:
        self.invalidated.append(task_id)


@pytest.fixture
def cache() -> RecordingCache:
    return RecordingCache()


@pytest.fixture
def processor(repository: FakeRepository, cache: RecordingCache) -> TaskProcessor:
    return TaskProcessor(repository, cache, work_seconds=0)


async def test_pending_task_is_completed_and_cache_invalidated(
    repository: FakeRepository, cache: RecordingCache, processor: TaskProcessor
) -> None:
    task = await repository.create_task("secret title")

    outcome = await processor.handle(b'{"task_id": %d}' % task.id)

    assert outcome is Outcome.ACK
    assert repository.tasks[task.id].status == "completed"
    assert cache.invalidated == [task.id, task.id]


async def test_redelivered_completed_task_is_not_reverted(
    repository: FakeRepository, cache: RecordingCache, processor: TaskProcessor
) -> None:
    task = await repository.create_task("done")
    await processor.handle(b'{"task_id": %d}' % task.id)
    cache.invalidated.clear()

    outcome = await processor.handle(b'{"task_id": %d}' % task.id)

    assert outcome is Outcome.ACK
    assert repository.tasks[task.id].status == "completed"
    assert cache.invalidated == []


async def test_task_left_in_progress_by_a_crash_is_resumed(
    repository: FakeRepository, processor: TaskProcessor
) -> None:
    task = await repository.create_task("interrupted")
    await repository.transition_task_status(task.id, ("pending",), "in_progress")

    outcome = await processor.handle(b'{"task_id": %d}' % task.id)

    assert outcome is Outcome.ACK
    assert repository.tasks[task.id].status == "completed"


async def test_deleted_task_is_acknowledged_and_skipped(processor: TaskProcessor) -> None:
    assert await processor.handle(b'{"task_id": 404}') is Outcome.ACK


@pytest.mark.parametrize("body", [b"garbage", b'{"task_id": "x"}', b"{}"])
async def test_malformed_message_is_dead_lettered(processor: TaskProcessor, body: bytes) -> None:
    assert await processor.handle(body) is Outcome.DEAD_LETTER


async def test_database_outage_is_retried(
    repository: FakeRepository, processor: TaskProcessor
) -> None:
    task = await repository.create_task("retry me")
    repository.unavailable = True

    assert await processor.handle(b'{"task_id": %d}' % task.id) is Outcome.RETRY


async def test_unexpected_error_is_dead_lettered(cache: RecordingCache) -> None:
    class BrokenRepository(FakeRepository):
        async def transition_task_status(self, *args: object, **kwargs: object) -> None:
            raise ZeroDivisionError

    processor = TaskProcessor(BrokenRepository(), cache, work_seconds=0)

    assert await processor.handle(b'{"task_id": 1}') is Outcome.DEAD_LETTER


class FailingCompletionRepository(FakeRepository):
    async def transition_task_status(
        self, task_id: int, from_statuses: Sequence[str], to_status: str
    ) -> Task | None:
        if to_status == "completed":
            raise ZeroDivisionError
        return await super().transition_task_status(task_id, from_statuses, to_status)


class UnavailableOnCompletionRepository(FakeRepository):
    async def transition_task_status(
        self, task_id: int, from_statuses: Sequence[str], to_status: str
    ) -> Task | None:
        if to_status == "completed":
            raise DatabaseUnavailableError("OperationalError")
        return await super().transition_task_status(task_id, from_statuses, to_status)


async def test_unexpected_error_marks_task_failed_and_dead_letters(
    cache: RecordingCache,
) -> None:
    repository = FailingCompletionRepository()
    task = await repository.create_task("poison")
    processor = TaskProcessor(repository, cache, work_seconds=0)

    outcome = await processor.handle(b'{"task_id": %d}' % task.id)

    assert outcome is Outcome.DEAD_LETTER
    assert repository.tasks[task.id].status == "failed"
    assert cache.invalidated == [task.id, task.id]


async def test_unexpected_error_still_dead_letters_when_marking_failed_fails(
    cache: RecordingCache, caplog: pytest.LogCaptureFixture
) -> None:
    class BrokenRepository(FakeRepository):
        async def transition_task_status(self, *args: object, **kwargs: object) -> None:
            raise ZeroDivisionError

    caplog.set_level(logging.ERROR, logger="tasks_api.worker")
    processor = TaskProcessor(BrokenRepository(), cache, work_seconds=0)

    assert await processor.handle(b'{"task_id": 7}') is Outcome.DEAD_LETTER
    assert "could not mark task 7 failed: ZeroDivisionError" in caplog.text


async def test_database_outage_on_final_delivery_marks_task_failed(
    cache: RecordingCache,
) -> None:
    repository = UnavailableOnCompletionRepository()
    task = await repository.create_task("flaky")
    processor = TaskProcessor(repository, cache, work_seconds=0, max_retry_attempts=5)
    outcome = await processor.handle(b'{"task_id": %d}' % task.id, attempt=4)

    assert outcome is Outcome.DEAD_LETTER
    assert repository.tasks[task.id].status == "failed"


async def test_database_outage_on_final_delivery_retries_when_task_cannot_be_marked(
    repository: FakeRepository, cache: RecordingCache
) -> None:
    task = await repository.create_task("still down")
    repository.unavailable = True
    processor = TaskProcessor(repository, cache, work_seconds=0, max_retry_attempts=5)

    outcome = await processor.handle(b'{"task_id": %d}' % task.id, attempt=4)

    assert outcome is Outcome.RETRY


async def test_database_outage_before_final_delivery_is_retried(
    cache: RecordingCache,
) -> None:
    repository = UnavailableOnCompletionRepository()
    task = await repository.create_task("flaky")
    processor = TaskProcessor(repository, cache, work_seconds=0, max_retry_attempts=5)

    outcome = await processor.handle(b'{"task_id": %d}' % task.id, attempt=3)

    assert outcome is Outcome.RETRY
    assert repository.tasks[task.id].status == "in_progress"


@pytest.mark.parametrize("status", ["completed", "failed"])
async def test_terminal_task_is_acknowledged_and_skipped(
    repository: FakeRepository, processor: TaskProcessor, status: str
) -> None:
    task = await repository.create_task("terminal")
    await repository.transition_task_status(task.id, ("pending",), status)

    assert await processor.handle(b'{"task_id": %d}' % task.id) is Outcome.ACK
    assert repository.tasks[task.id].status == status


@pytest.mark.parametrize(
    ("headers", "expected"),
    [({}, 0), ({"x-delivery-count": 3}, 3), ({"x-delivery-count": "x"}, 0), (None, 0)],
)
def test_attempt_is_read_from_quorum_header(
    headers: dict[str, object] | None, expected: int
) -> None:
    assert attempt_of(headers) == expected


def test_attempt_is_the_larger_of_broker_and_task_counters() -> None:
    assert attempt_of({"x-delivery-count": 2, "x-task-attempt": 6}) == 6
    assert attempt_of({"x-delivery-count": 4, "x-task-attempt": True}) == 4


@dataclass
class FakeIncomingMessage:
    body: bytes = b'{"task_id": 1}'
    headers: dict[str, object] = field(default_factory=dict)
    actions: list[str] = field(default_factory=list)

    async def ack(self) -> None:
        self.actions.append("ack")

    async def reject(self, requeue: bool = False) -> None:
        self.actions.append(f"reject(requeue={requeue})")


@dataclass
class FakeRepublisher:
    succeeds: bool = True
    raises: bool = False
    bodies: list[bytes] = field(default_factory=list)

    async def __call__(self, body: bytes, attempt: int) -> bool:
        if self.raises:
            raise ConnectionResetError
        self.bodies.append(body)
        return self.succeeds


async def test_settle_acknowledges_ack_outcome() -> None:
    message = FakeIncomingMessage()

    await settle(message, Outcome.ACK, 0, FakeRepublisher())

    assert message.actions == ["ack"]


async def test_settle_dead_letters_without_requeue() -> None:
    message = FakeIncomingMessage()
    republisher = FakeRepublisher()

    await settle(message, Outcome.DEAD_LETTER, 0, republisher)

    assert message.actions == ["reject(requeue=False)"]
    assert republisher.bodies == []


async def test_settle_retry_republishes_fresh_copy_then_acks() -> None:
    message = FakeIncomingMessage(body=b'{"task_id": 9}')
    republisher = FakeRepublisher()

    await settle(message, Outcome.RETRY, 0, republisher)

    assert republisher.bodies == [b'{"task_id": 9}']
    assert message.actions == ["ack"]


@pytest.mark.parametrize(
    "republisher", [FakeRepublisher(succeeds=False), FakeRepublisher(raises=True)]
)
async def test_settle_retry_requeues_when_republish_fails(republisher: FakeRepublisher) -> None:
    message = FakeIncomingMessage()

    await settle(message, Outcome.RETRY, 0, republisher)

    assert message.actions == ["reject(requeue=True)"]


async def test_settle_retry_waits_for_retry_delay_before_republishing() -> None:
    message = FakeIncomingMessage()
    loop = asyncio.get_running_loop()
    started = loop.time()

    await settle(message, Outcome.RETRY, 0.05, FakeRepublisher())

    assert loop.time() - started >= 0.05


async def test_worker_logs_only_ids(
    repository: FakeRepository, processor: TaskProcessor, caplog: pytest.LogCaptureFixture
) -> None:
    caplog.set_level(logging.DEBUG, logger="tasks_api.worker")
    task = await repository.create_task("patient record 123")

    await processor.handle(b'{"task_id": %d}' % task.id)

    assert caplog.records
    assert "patient record" not in caplog.text


async def test_sweeper_republishes_stale_pending_tasks_when_queue_is_empty(
    repository: FakeRepository,
) -> None:
    stale = await repository.create_task("lost publish")
    done = await repository.create_task("done")
    await repository.transition_task_status(done.id, ("pending",), "completed")
    published: list[int] = []

    async def publish(task_id: int) -> bool:
        published.append(task_id)
        return True

    async def empty_backlog() -> int:
        return 0

    sweeper = StalePendingSweeper(repository, publish, empty_backlog, stale_after=60, batch_size=10)

    assert await sweeper.sweep() == 1
    assert published == [stale.id]


async def test_sweeper_waits_while_queue_has_backlog(repository: FakeRepository) -> None:
    await repository.create_task("queued")
    published: list[int] = []

    async def publish(task_id: int) -> bool:
        published.append(task_id)
        return True

    async def busy_backlog() -> int:
        return 3

    sweeper = StalePendingSweeper(repository, publish, busy_backlog, stale_after=60, batch_size=10)

    assert await sweeper.sweep() == 0
    assert published == []


async def test_in_flight_tracker_waits_for_handler() -> None:
    tracker = InFlightTracker()
    release = asyncio.Event()

    async def handler() -> None:
        with tracker.track():
            await release.wait()

    running = asyncio.create_task(handler())
    await asyncio.sleep(0)

    assert await tracker.wait_idle(within_seconds=0.01) is False
    release.set()
    assert await tracker.wait_idle(within_seconds=1) is True
    await running


@dataclass
class Recorder:
    events: list[str] = field(default_factory=list)


class FakeQueue:
    def __init__(self, recorder: Recorder) -> None:
        self.recorder = recorder

    async def cancel(self, consumer_tag: str) -> None:
        self.recorder.events.append("cancel-consumer")


class FakeClosable:
    def __init__(self, recorder: Recorder, name: str) -> None:
        self.recorder = recorder
        self.name = name
        self.is_closed = False

    async def close(self) -> None:
        self.recorder.events.append(f"close-{self.name}")


@dataclass
class FakeExchange:
    published: list[tuple[bytes, str]] = field(default_factory=list)
    messages: list[Message] = field(default_factory=list)

    async def publish(self, message: Message, routing_key: str, **options: object) -> None:
        self.published.append((message.body, routing_key))
        self.messages.append(message)


@dataclass
class FakeChannel:
    default_exchange: FakeExchange = field(default_factory=FakeExchange)
    is_closed: bool = False


@dataclass
class FakeDeclaredQueue:
    message_count: int | None


@dataclass
class FakeBacklogQueue:
    message_count: int | None

    async def declare(self) -> FakeDeclaredQueue:
        return FakeDeclaredQueue(self.message_count)


async def test_republish_publishes_task_message_to_work_queue() -> None:
    worker = TaskWorker(WORKER_ENV)
    channel = FakeChannel()
    worker._channel = channel

    assert await worker.republish(42) is True
    assert channel.default_exchange.published == [(b'{"task_id": 42}', "tasks.work")]


async def test_republish_body_publishes_raw_body_to_work_queue() -> None:
    worker = TaskWorker(WORKER_ENV)
    channel = FakeChannel()
    worker._channel = channel

    assert await worker.republish_body(b'{"task_id": 5}', 2) is True
    assert channel.default_exchange.published == [(b'{"task_id": 5}', "tasks.work")]


def retrying_worker(repository: FakeRepository, attempts: int) -> tuple[TaskWorker, FakeChannel]:
    env = WORKER_ENV | {"WORKER_WORK_SECONDS": "0", "WORKER_RETRY_DELAY_SECONDS": "0"}
    worker = TaskWorker(env | {"WORKER_MAX_RETRY_ATTEMPTS": str(attempts)})
    worker.processor.repository = repository
    worker.processor.cache = RecordingCache()
    worker._channel = FakeChannel()
    return worker, worker._channel


def next_delivery(channel: FakeChannel) -> FakeIncomingMessage:
    copy = channel.default_exchange.messages[-1]
    return FakeIncomingMessage(body=copy.body, headers=dict(copy.headers))


async def test_persistent_outage_is_dead_lettered_once_retry_budget_is_spent() -> None:
    repository = UnavailableOnCompletionRepository()
    task = await repository.create_task("flaky")
    worker, channel = retrying_worker(repository, attempts=3)
    deliveries = [FakeIncomingMessage(body=b'{"task_id": %d}' % task.id)]

    for _ in range(3):
        await worker.on_message(deliveries[-1])
        deliveries.append(next_delivery(channel))

    assert [m.actions for m in deliveries[:3]] == [["ack"], ["ack"], ["reject(requeue=False)"]]
    copies = channel.default_exchange.messages
    assert [m.headers for m in copies] == [{"x-task-attempt": 1}, {"x-task-attempt": 2}]
    assert repository.tasks[task.id].status == "failed"


async def test_final_attempt_keeps_retrying_when_task_cannot_be_marked_failed() -> None:
    repository = FakeRepository()
    task = await repository.create_task("still down")
    repository.unavailable = True
    worker, channel = retrying_worker(repository, attempts=3)
    final = FakeIncomingMessage(body=b'{"task_id": %d}' % task.id, headers={"x-task-attempt": 2})

    await worker.on_message(final)

    assert final.actions == ["ack"]
    assert next_delivery(channel).headers == {"x-task-attempt": 3}


@pytest.mark.parametrize("channel", [None, FakeChannel(is_closed=True)])
async def test_republish_is_skipped_without_open_channel(channel: FakeChannel | None) -> None:
    worker = TaskWorker(WORKER_ENV)
    worker._channel = channel

    assert await worker.republish(1) is False
    assert await worker.republish_body(b'{"task_id": 1}', 1) is False


@pytest.mark.parametrize(
    ("queue", "expected"), [(None, 0), (FakeBacklogQueue(None), 0), (FakeBacklogQueue(7), 7)]
)
async def test_backlog_size_reports_queue_message_count(
    queue: FakeBacklogQueue | None, expected: int
) -> None:
    worker = TaskWorker(WORKER_ENV)
    worker._queue = queue

    assert await worker.backlog_size() == expected


async def test_stop_drains_in_flight_message_before_closing_resources() -> None:
    recorder = Recorder()
    worker = TaskWorker(WORKER_ENV)
    worker._queue = FakeQueue(recorder)
    worker._consumer_tag = "ctag"
    worker._channel = FakeClosable(recorder, "channel")
    worker._connection = FakeClosable(recorder, "connection")
    worker.cache = FakeClosable(recorder, "cache")
    worker.database = FakeClosable(recorder, "database")

    async def in_flight_handler() -> None:
        with worker.in_flight.track():
            await asyncio.sleep(0.05)
            recorder.events.append("handler-finished")

    handler = asyncio.create_task(in_flight_handler())
    await asyncio.sleep(0)
    await worker.stop()
    await handler

    assert recorder.events == [
        "cancel-consumer",
        "handler-finished",
        "close-channel",
        "close-connection",
        "close-cache",
        "close-database",
    ]


class FailingWorker:
    def __init__(self) -> None:
        self.closed = False

    async def start(self) -> None:
        raise ConnectionRefusedError("broker down")

    async def stop(self) -> None:
        raise AssertionError("stop must not run after failed start")

    async def close(self) -> None:
        self.closed = True


async def test_startup_failure_cleans_up_and_exits_non_zero() -> None:
    worker = FailingWorker()

    exit_code = await run_worker(worker, asyncio.Event())

    assert exit_code == 1
    assert worker.closed is True


class HealthyWorker:
    def __init__(self) -> None:
        self.stopped = False

    async def start(self) -> None:
        return None

    async def stop(self) -> None:
        self.stopped = True

    async def close(self) -> None:
        return None


async def test_signal_stops_worker_and_exits_zero() -> None:
    worker = HealthyWorker()
    stop_event = asyncio.Event()
    stop_event.set()

    exit_code = await run_worker(worker, stop_event)

    assert exit_code == 0
    assert worker.stopped is True
