import asyncio
import logging
from dataclasses import dataclass, field

import pytest

from tasks_api.worker import (
    InFlightTracker,
    Outcome,
    StalePendingSweeper,
    TaskProcessor,
    TaskWorker,
    run_worker,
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
