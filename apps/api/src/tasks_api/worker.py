import asyncio
import contextlib
import json
import logging
import os
import signal
import sys

import aio_pika

from tasks_api.config import (
    load_database_settings,
    load_log_level,
    load_rabbitmq_settings,
)
from tasks_api.database import Database, PostgresTaskRepository
from tasks_api.logging_setup import configure_logging

logger = logging.getLogger("tasks_api.worker")


class TaskWorker:
    def __init__(self) -> None:
        self.env = os.environ
        self.db_settings = load_database_settings(self.env)
        self.rmq_settings = load_rabbitmq_settings(self.env)
        self.database = Database(self.db_settings)
        self.repository = PostgresTaskRepository(self.database)
        self._running = False
        self._connection: aio_pika.abc.AbstractRobustConnection | None = None
        self._channel: aio_pika.abc.AbstractRobustChannel | None = None

    async def start(self) -> None:
        logger.info("starting tasks worker...")
        await self.database.open()
        self._running = True

        url = self.rmq_settings.get_url()
        logger.info(
            "connecting to rabbitmq at %s:%s...", self.rmq_settings.host, self.rmq_settings.port
        )
        self._connection = await aio_pika.connect_robust(url, timeout=self.rmq_settings.timeout)
        self._channel = await self._connection.channel()
        await self._channel.set_qos(prefetch_count=1)

        queue = await self._channel.declare_queue(self.rmq_settings.queue_name, durable=True)
        logger.info("worker ready, listening on queue '%s'", self.rmq_settings.queue_name)

        async with queue.iterator() as queue_iter:
            async for message in queue_iter:
                if not self._running:
                    break
                await self.process_message(message)

    async def process_message(self, message: aio_pika.abc.AbstractIncomingMessage) -> None:
        # manual_ack / auto requeue on error
        async with message.process(requeue=True):
            try:
                data = json.loads(message.body.decode("utf-8"))
                task_id = int(data["task_id"])
                title = data.get("title", "")
                logger.info("received task %s: '%s'", task_id, title)

                # 1. Update status to in_progress
                await self.repository.update_task_status(task_id, "in_progress")
                logger.info("task %s status -> in_progress", task_id)

                # 2. Simulate processing work
                await asyncio.sleep(1.0)

                # 3. Update status to completed
                await self.repository.update_task_status(task_id, "completed")
                logger.info("task %s status -> completed", task_id)
            except Exception as error:
                logger.error("error processing message: %s", error)
                raise

    async def stop(self) -> None:
        logger.info("stopping tasks worker...")
        self._running = False
        if self._channel is not None and not self._channel.is_closed:
            await self._channel.close()
        if self._connection is not None and not self._connection.is_closed:
            await self._connection.close()
        await self.database.close()
        logger.info("tasks worker stopped gracefully")


async def async_main() -> None:
    configure_logging(load_log_level(os.environ))
    worker = TaskWorker()

    loop = asyncio.get_running_loop()
    stop_event = asyncio.Event()

    def signal_handler() -> None:
        logger.info("termination signal received")
        stop_event.set()

    for sig in (signal.SIGINT, signal.SIGTERM):
        with contextlib.suppress(NotImplementedError):
            loop.add_signal_handler(sig, signal_handler)

    worker_task = asyncio.create_task(worker.start())
    stop_waiter = asyncio.create_task(stop_event.wait())

    _done, pending = await asyncio.wait(
        [worker_task, stop_waiter],
        return_when=asyncio.FIRST_COMPLETED,
    )

    if stop_event.is_set():
        await worker.stop()
    for task in pending:
        task.cancel()


def main() -> None:
    try:
        asyncio.run(async_main())
    except (KeyboardInterrupt, SystemExit):
        sys.exit(0)


if __name__ == "__main__":
    main()
