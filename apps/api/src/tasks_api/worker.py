import asyncio
import contextlib
import logging
import os
import signal
import sys
from collections.abc import Awaitable, Callable, Iterator, Mapping
from enum import StrEnum
from typing import Protocol

import aio_pika
from aio_pika.abc import AbstractIncomingMessage

from tasks_api.cache import CacheService
from tasks_api.config import (
    DEFAULT_MAX_RETRY_ATTEMPTS,
    load_database_settings,
    load_log_level,
    load_rabbitmq_settings,
    load_redis_settings,
    load_worker_settings,
)
from tasks_api.database import Database, PostgresTaskRepository
from tasks_api.logging_setup import configure_logging
from tasks_api.queue import (
    build_message,
    build_task_message,
    declare_task_topology,
    decode_task_id,
)
from tasks_api.repository import DatabaseUnavailableError, TaskRepository

logger = logging.getLogger("tasks_api.worker")

PENDING = "pending"
IN_PROGRESS = "in_progress"
COMPLETED = "completed"
FAILED = "failed"
STARTABLE_STATUSES = (PENDING, IN_PROGRESS)
COMPLETABLE_STATUSES = (IN_PROGRESS,)
FAILABLE_STATUSES = (PENDING, IN_PROGRESS)
DELIVERY_COUNT_HEADER = "x-delivery-count"
TASK_ATTEMPT_HEADER = "x-task-attempt"
EXIT_OK = 0
EXIT_STARTUP_FAILED = 1


class Outcome(StrEnum):
    ACK = "ack"
    DEAD_LETTER = "dead_letter"
    RETRY = "retry"


def counter_of(headers: Mapping[str, object] | None, name: str) -> int:
    count = (headers or {}).get(name)
    if isinstance(count, bool) or not isinstance(count, int):
        return 0
    return count


def attempt_of(headers: Mapping[str, object] | None) -> int:
    return max(counter_of(headers, DELIVERY_COUNT_HEADER), counter_of(headers, TASK_ATTEMPT_HEADER))


class CacheInvalidator(Protocol):
    async def invalidate(self, task_id: int | None = None) -> None: ...


class Closable(Protocol):
    async def close(self) -> None: ...


class Runnable(Protocol):
    async def start(self) -> None: ...

    async def stop(self) -> None: ...

    async def close(self) -> None: ...


class TaskProcessor:
    def __init__(
        self,
        repository: TaskRepository,
        cache: CacheInvalidator,
        work_seconds: float,
        max_retry_attempts: int = DEFAULT_MAX_RETRY_ATTEMPTS,
    ) -> None:
        self.repository = repository
        self.cache = cache
        self.work_seconds = work_seconds
        self.max_retry_attempts = max_retry_attempts

    async def handle(self, body: bytes, attempt: int = 0) -> Outcome:
        task_id = decode_task_id(body)
        if task_id is None:
            logger.error("dead-lettering malformed message")
            return Outcome.DEAD_LETTER
        try:
            return await self._process(task_id)
        except DatabaseUnavailableError as error:
            logger.warning("database unavailable for task %s: %s", task_id, error)
            return await self._outcome_for_unavailable_database(task_id, attempt)
        except Exception as error:
            logger.error("dead-lettering task %s after %s", task_id, type(error).__name__)
            await self._mark_failed(task_id)
            return Outcome.DEAD_LETTER

    def _is_final_attempt(self, attempt: int) -> bool:
        return attempt >= self.max_retry_attempts - 1

    async def _outcome_for_unavailable_database(self, task_id: int, attempt: int) -> Outcome:
        if not self._is_final_attempt(attempt):
            return Outcome.RETRY
        if await self._mark_failed(task_id):
            logger.error("dead-lettering task %s on its final attempt", task_id)
            return Outcome.DEAD_LETTER
        return Outcome.RETRY

    async def _mark_failed(self, task_id: int) -> bool:
        try:
            await self._transition(task_id, FAILABLE_STATUSES, FAILED)
        except Exception as error:
            logger.error("could not mark task %s failed: %s", task_id, type(error).__name__)
            return False
        return True

    async def _process(self, task_id: int) -> Outcome:
        if not await self._transition(task_id, STARTABLE_STATUSES, IN_PROGRESS):
            logger.info("task %s is already completed or deleted, skipping", task_id)
            return Outcome.ACK
        await asyncio.sleep(self.work_seconds)
        if not await self._transition(task_id, COMPLETABLE_STATUSES, COMPLETED):
            logger.info("task %s changed while processing, skipping completion", task_id)
        return Outcome.ACK

    async def _transition(self, task_id: int, from_statuses: tuple[str, ...], to: str) -> bool:
        updated = await self.repository.transition_task_status(task_id, from_statuses, to)
        if updated is None:
            return False
        logger.info("task %s status -> %s", task_id, to)
        await self.cache.invalidate(task_id=task_id)
        return True


class InFlightTracker:
    def __init__(self) -> None:
        self._count = 0
        self._idle = asyncio.Event()
        self._idle.set()

    @contextlib.contextmanager
    def track(self) -> Iterator[None]:
        self._count += 1
        self._idle.clear()
        try:
            yield
        finally:
            self._count -= 1
            if self._count == 0:
                self._idle.set()

    async def wait_idle(self, within_seconds: float) -> bool:
        try:
            async with asyncio.timeout(within_seconds):
                await self._idle.wait()
        except TimeoutError:
            return False
        return True


class StalePendingSweeper:
    def __init__(
        self,
        repository: TaskRepository,
        publish: Callable[[int], Awaitable[bool]],
        backlog_size: Callable[[], Awaitable[int]],
        stale_after: float,
        batch_size: int,
    ) -> None:
        self.repository = repository
        self.publish = publish
        self.backlog_size = backlog_size
        self.stale_after = stale_after
        self.batch_size = batch_size

    async def sweep(self) -> int:
        if await self.backlog_size() > 0:
            return 0
        task_ids = await self.repository.list_stale_pending_task_ids(
            self.stale_after, self.batch_size
        )
        republished = [task_id for task_id in task_ids if await self.publish(task_id)]
        if republished:
            logger.warning("republished stale pending tasks %s", republished)
        return len(republished)


Republisher = Callable[[bytes, int], Awaitable[bool]]


async def republish_quietly(body: bytes, attempt: int, republish: Republisher) -> bool:
    try:
        return await republish(body, attempt)
    except Exception as error:
        logger.warning("could not republish message for retry: %s", type(error).__name__)
        return False


async def retry_later(
    message: AbstractIncomingMessage, retry_delay: float, republish: Republisher
) -> None:
    await asyncio.sleep(retry_delay)
    next_attempt = attempt_of(message.headers) + 1
    if await republish_quietly(message.body, next_attempt, republish):
        await message.ack()
        return
    await message.reject(requeue=True)


async def settle(
    message: AbstractIncomingMessage,
    outcome: Outcome,
    retry_delay: float,
    republish: Republisher,
) -> None:
    if outcome is Outcome.ACK:
        await message.ack()
    elif outcome is Outcome.DEAD_LETTER:
        await message.reject(requeue=False)
    else:
        await retry_later(message, retry_delay, republish)


async def close_quietly(resource: Closable | None, name: str) -> None:
    if resource is None:
        return
    try:
        await resource.close()
    except Exception as error:
        logger.warning("error closing %s: %s", name, type(error).__name__)


class TaskWorker:
    def __init__(self, env: Mapping[str, str]) -> None:
        self.settings = load_worker_settings(env)
        self.rmq_settings = load_rabbitmq_settings(env)
        self.database = Database(load_database_settings(env))
        self.cache = CacheService(load_redis_settings(env))
        self.repository = PostgresTaskRepository(self.database)
        self.processor = TaskProcessor(
            self.repository,
            self.cache,
            self.settings.work_seconds,
            self.settings.max_retry_attempts,
        )
        self.sweeper = StalePendingSweeper(
            self.repository,
            self.republish,
            self.backlog_size,
            self.settings.stale_pending_seconds,
            self.settings.sweep_batch_size,
        )
        self.in_flight = InFlightTracker()
        self._connection: aio_pika.abc.AbstractRobustConnection | None = None
        self._channel: aio_pika.abc.AbstractChannel | None = None
        self._queue: aio_pika.abc.AbstractQueue | None = None
        self._consumer_tag: str | None = None
        self._sweep_task: asyncio.Task[None] | None = None

    async def start(self) -> None:
        logger.info("starting tasks worker")
        await self.database.open()
        await self.cache.open()
        logger.info(
            "connecting to rabbitmq at %s:%s", self.rmq_settings.host, self.rmq_settings.port
        )
        self._connection = await aio_pika.connect_robust(
            self.rmq_settings.get_url(), timeout=self.rmq_settings.timeout
        )
        self._channel = await self._connection.channel()
        await self._channel.set_qos(prefetch_count=1)
        self._queue = await declare_task_topology(self._channel, self.rmq_settings)
        self._consumer_tag = await self._queue.consume(self.on_message)
        self._sweep_task = asyncio.create_task(self.run_sweeps())
        logger.info("worker ready, listening on queue '%s'", self.rmq_settings.queue_name)

    async def on_message(self, message: AbstractIncomingMessage) -> None:
        with self.in_flight.track():
            outcome = await self.processor.handle(message.body, attempt_of(message.headers))
            try:
                await settle(
                    message, outcome, self.settings.retry_delay_seconds, self.republish_body
                )
            except Exception as error:
                logger.warning("could not settle message: %s", type(error).__name__)

    async def republish(self, task_id: int) -> bool:
        return await self._publish(build_task_message(task_id))

    async def republish_body(self, body: bytes, attempt: int) -> bool:
        return await self._publish(build_message(body, {TASK_ATTEMPT_HEADER: attempt}))

    async def _publish(self, message: aio_pika.Message) -> bool:
        if self._channel is None or self._channel.is_closed:
            return False
        await self._channel.default_exchange.publish(
            message,
            routing_key=self.rmq_settings.queue_name,
            timeout=self.rmq_settings.timeout,
        )
        return True

    async def backlog_size(self) -> int:
        if self._queue is None:
            return 0
        declared = await self._queue.declare()
        return declared.message_count or 0

    async def run_sweeps(self) -> None:
        while True:
            await asyncio.sleep(self.settings.sweep_interval_seconds)
            try:
                await self.sweeper.sweep()
            except Exception as error:
                logger.warning("stale pending sweep failed: %s", type(error).__name__)

    async def _stop_sweeps(self) -> None:
        if self._sweep_task is None:
            return
        self._sweep_task.cancel()
        with contextlib.suppress(asyncio.CancelledError):
            await self._sweep_task
        self._sweep_task = None

    async def _cancel_consumer(self) -> None:
        if self._queue is None or self._consumer_tag is None:
            return
        try:
            await self._queue.cancel(self._consumer_tag)
        except Exception as error:
            logger.warning("could not cancel consumer: %s", type(error).__name__)
        self._consumer_tag = None

    async def stop(self) -> None:
        logger.info("stopping tasks worker")
        await self._stop_sweeps()
        await self._cancel_consumer()
        if not await self.in_flight.wait_idle(self.settings.shutdown_timeout_seconds):
            logger.warning("in-flight message did not finish in time, it will be redelivered")
        await self.close()
        logger.info("tasks worker stopped gracefully")

    async def close(self) -> None:
        await self._stop_sweeps()
        await close_quietly(self._channel, "channel")
        await close_quietly(self._connection, "connection")
        await close_quietly(self.cache, "cache")
        await close_quietly(self.database, "database")


async def run_worker(worker: Runnable, stop_event: asyncio.Event) -> int:
    try:
        await worker.start()
    except Exception as error:
        logger.error("worker failed to start: %s: %s", type(error).__name__, error)
        await worker.close()
        return EXIT_STARTUP_FAILED
    await stop_event.wait()
    await worker.stop()
    return EXIT_OK


def install_signal_handlers(stop_event: asyncio.Event) -> None:
    loop = asyncio.get_running_loop()

    def request_stop() -> None:
        logger.info("termination signal received")
        stop_event.set()

    for sig in (signal.SIGINT, signal.SIGTERM):
        with contextlib.suppress(NotImplementedError):
            loop.add_signal_handler(sig, request_stop)


async def async_main() -> int:
    configure_logging(load_log_level(os.environ))
    stop_event = asyncio.Event()
    install_signal_handlers(stop_event)
    return await run_worker(TaskWorker(os.environ), stop_event)


def main() -> None:
    sys.exit(asyncio.run(async_main()))


if __name__ == "__main__":
    main()
