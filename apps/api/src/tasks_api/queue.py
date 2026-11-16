import json
import logging
import time
from collections.abc import Callable

import aio_pika
from aio_pika.abc import AbstractChannel, AbstractQueue

from tasks_api.config import RabbitMQSettings

logger = logging.getLogger("tasks_api.queue")


def task_queue_arguments(settings: RabbitMQSettings) -> dict[str, str | int]:
    return {
        "x-queue-type": "quorum",
        "x-delivery-limit": settings.delivery_limit,
        "x-dead-letter-exchange": settings.dead_letter_exchange,
        "x-dead-letter-routing-key": settings.dead_letter_queue,
    }


async def declare_task_topology(
    channel: AbstractChannel, settings: RabbitMQSettings
) -> AbstractQueue:
    dead_letter_exchange = await channel.declare_exchange(
        settings.dead_letter_exchange, aio_pika.ExchangeType.DIRECT, durable=True
    )
    dead_letter_queue = await channel.declare_queue(
        settings.dead_letter_queue, durable=True, arguments={"x-queue-type": "quorum"}
    )
    await dead_letter_queue.bind(dead_letter_exchange, routing_key=settings.dead_letter_queue)
    return await channel.declare_queue(
        settings.queue_name, durable=True, arguments=task_queue_arguments(settings)
    )


def build_message(body: bytes, headers: dict[str, int | str] | None = None) -> aio_pika.Message:
    return aio_pika.Message(
        body=body,
        headers=headers,
        delivery_mode=aio_pika.DeliveryMode.PERSISTENT,
        content_type="application/json",
    )


def build_task_message(task_id: int) -> aio_pika.Message:
    return build_message(json.dumps({"task_id": task_id}).encode("utf-8"))


def decode_task_id(body: bytes) -> int | None:
    try:
        payload = json.loads(body.decode("utf-8"))
    except (UnicodeDecodeError, json.JSONDecodeError):
        return None
    if not isinstance(payload, dict):
        return None
    task_id = payload.get("task_id")
    if isinstance(task_id, bool) or not isinstance(task_id, int) or task_id < 1:
        return None
    return task_id


class RabbitMQPublisher:
    def __init__(
        self, settings: RabbitMQSettings, clock: Callable[[], float] = time.monotonic
    ) -> None:
        self.settings = settings
        self.clock = clock
        self._connection: aio_pika.abc.AbstractRobustConnection | None = None
        self._channel: aio_pika.abc.AbstractRobustChannel | None = None
        self._retry_not_before = 0.0

    @property
    def is_enabled(self) -> bool:
        return self.settings.enabled

    @property
    def _in_backoff(self) -> bool:
        return self.clock() < self._retry_not_before

    async def open(self) -> None:
        if not self.is_enabled:
            logger.info("rabbitmq publisher disabled")
            return
        try:
            self._connection = await aio_pika.connect_robust(
                self.settings.get_url(), timeout=self.settings.timeout
            )
            self._channel = await self._connection.channel()
            await declare_task_topology(self._channel, self.settings)
            logger.info(
                "connected to rabbitmq at %s:%s, queue '%s' ready",
                self.settings.host,
                self.settings.port,
                self.settings.queue_name,
            )
        except Exception as error:
            self._retry_not_before = self.clock() + self.settings.reconnect_backoff
            logger.warning("could not connect to rabbitmq: %s", type(error).__name__)
            await self._reset_connection()

    async def close(self) -> None:
        channel, connection = self._channel, self._connection
        self._channel = None
        self._connection = None
        if channel is not None and not channel.is_closed:
            await channel.close()
        if connection is not None and not connection.is_closed:
            await connection.close()

    async def _reset_connection(self) -> None:
        try:
            await self.close()
        except Exception as error:
            logger.warning("error while closing rabbitmq connection: %s", type(error).__name__)

    async def _ensure_channel(self) -> aio_pika.abc.AbstractRobustChannel | None:
        if self._channel is not None and not self._channel.is_closed:
            return self._channel
        if self._in_backoff:
            return None
        await self.open()
        return self._channel

    async def publish_task(self, task_id: int) -> bool:
        if not self.is_enabled:
            return False
        try:
            channel = await self._ensure_channel()
            if channel is None:
                logger.warning("rabbitmq unavailable, task %s left for the pending sweep", task_id)
                return False
            await channel.default_exchange.publish(
                build_task_message(task_id),
                routing_key=self.settings.queue_name,
                timeout=self.settings.timeout,
            )
        except Exception as error:
            self._retry_not_before = self.clock() + self.settings.reconnect_backoff
            logger.error("failed to publish task %s: %s", task_id, type(error).__name__)
            await self._reset_connection()
            return False
        logger.info("task %s published to queue '%s'", task_id, self.settings.queue_name)
        return True
