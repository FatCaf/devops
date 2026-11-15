import json
import logging

import aio_pika

from tasks_api.config import RabbitMQSettings

logger = logging.getLogger("tasks_api.queue")


class RabbitMQPublisher:
    def __init__(self, settings: RabbitMQSettings) -> None:
        self.settings = settings
        self._connection: aio_pika.abc.AbstractRobustConnection | None = None
        self._channel: aio_pika.abc.AbstractRobustChannel | None = None
        self._queue: aio_pika.abc.AbstractRobustQueue | None = None

    @property
    def is_enabled(self) -> bool:
        return self.settings.enabled

    async def open(self) -> None:
        if not self.is_enabled:
            logger.info("rabbitmq publisher disabled")
            return
        try:
            url = self.settings.get_url()
            self._connection = await aio_pika.connect_robust(url, timeout=self.settings.timeout)
            self._channel = await self._connection.channel()
            self._queue = await self._channel.declare_queue(self.settings.queue_name, durable=True)
            logger.info(
                "connected to rabbitmq at %s:%s, queue '%s' ready",
                self.settings.host,
                self.settings.port,
                self.settings.queue_name,
            )
        except Exception as error:
            logger.warning("could not connect to rabbitmq at startup: %s", error)

    async def close(self) -> None:
        if self._channel is not None and not self._channel.is_closed:
            await self._channel.close()
            self._channel = None
        if self._connection is not None and not self._connection.is_closed:
            await self._connection.close()
            self._connection = None

    async def publish_task(self, task_id: int, title: str) -> bool:
        if not self.is_enabled:
            return False
        try:
            if self._channel is None or self._channel.is_closed:
                await self.open()
            if self._channel is None:
                logger.warning("rabbitmq channel not available for publishing task %s", task_id)
                return False

            payload = json.dumps({"task_id": task_id, "title": title}).encode("utf-8")
            message = aio_pika.Message(
                body=payload,
                delivery_mode=aio_pika.DeliveryMode.PERSISTENT,
                content_type="application/json",
            )
            await self._channel.default_exchange.publish(
                message,
                routing_key=self.settings.queue_name,
            )
            logger.info("task %s published to queue '%s'", task_id, self.settings.queue_name)
            return True
        except Exception as error:
            logger.error("failed to publish task %s to rabbitmq: %s", task_id, error)
            return False
