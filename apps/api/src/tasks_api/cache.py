import json
import logging
from collections.abc import Sequence

import redis.asyncio as redis
from redis.exceptions import RedisError

from tasks_api.config import RedisSettings
from tasks_api.metrics import CacheMetrics
from tasks_api.models import Task

logger = logging.getLogger("tasks_api.cache")


class CacheUnavailableError(Exception):
    """Raised when Redis is unreachable or connection fails."""


class CacheService:
    def __init__(self, settings: RedisSettings, metrics: CacheMetrics | None = None) -> None:
        self.settings = settings
        self.metrics = metrics
        self._client: redis.Redis | None = None

    async def open(self) -> None:
        if not self.settings.enabled:
            logger.info("redis cache disabled")
            return
        password = self.settings.password.resolve() if self.settings.password else None
        self._client = redis.Redis(
            host=self.settings.host,
            port=self.settings.port,
            password=password,
            socket_timeout=self.settings.timeout,
            socket_connect_timeout=self.settings.timeout,
            decode_responses=True,
        )
        try:
            await self._client.ping()
            logger.info("connected to redis cache at %s:%s", self.settings.host, self.settings.port)
        except (RedisError, OSError) as error:
            logger.warning(
                "could not connect to redis at startup: %s (will retry on requests)", error
            )
            if self.metrics:
                self.metrics.record_error("startup_ping")

    async def close(self) -> None:
        if self._client is not None:
            await self._client.aclose()
            self._client = None

    @property
    def is_enabled(self) -> bool:
        return self.settings.enabled and self._client is not None

    async def get_task(self, task_id: int) -> Task | None:
        if not self.is_enabled or self._client is None:
            raise CacheUnavailableError("cache is disabled or client not initialized")
        key = f"task:{task_id}"
        try:
            raw = await self._client.get(key)
        except (RedisError, OSError) as error:
            logger.warning("cache get_task connection error for key %s: %s", key, error)
            if self.metrics:
                self.metrics.record_error("get_task")
            raise CacheUnavailableError(str(error)) from error
        except ValueError as error:
            logger.warning("cache get_task corrupt data for key %s: %s", key, error)
            return None

        if raw is None:
            if self.metrics:
                self.metrics.record_miss("/tasks/{task_id}")
            return None
        if self.metrics:
            self.metrics.record_hit("/tasks/{task_id}")
        data = json.loads(raw)
        return Task.model_validate(data)

    async def set_task(self, task: Task) -> None:
        if not self.is_enabled or self._client is None:
            return
        key = f"task:{task.id}"
        try:
            raw = task.model_dump_json()
            await self._client.set(key, raw, ex=self.settings.ttl_seconds)
        except (RedisError, OSError) as error:
            logger.warning("cache set_task error for key %s: %s", key, error)
            if self.metrics:
                self.metrics.record_error("set_task")

    async def get_tasks_list(self, limit: int, offset: int) -> list[Task] | None:
        if not self.is_enabled or self._client is None:
            raise CacheUnavailableError("cache is disabled or client not initialized")
        key = f"tasks:list:{limit}:{offset}"
        try:
            raw = await self._client.get(key)
        except (RedisError, OSError) as error:
            logger.warning("cache get_tasks_list connection error for key %s: %s", key, error)
            if self.metrics:
                self.metrics.record_error("get_tasks_list")
            raise CacheUnavailableError(str(error)) from error
        except ValueError as error:
            logger.warning("cache get_tasks_list corrupt data for key %s: %s", key, error)
            return None

        if raw is None:
            if self.metrics:
                self.metrics.record_miss("/tasks")
            return None
        if self.metrics:
            self.metrics.record_hit("/tasks")
        items = json.loads(raw)
        return [Task.model_validate(item) for item in items]

    async def set_tasks_list(self, limit: int, offset: int, tasks: Sequence[Task]) -> None:
        if not self.is_enabled or self._client is None:
            return
        key = f"tasks:list:{limit}:{offset}"
        try:
            raw = json.dumps([task.model_dump(mode="json") for task in tasks])
            await self._client.set(key, raw, ex=self.settings.ttl_seconds)
        except (RedisError, OSError) as error:
            logger.warning("cache set_tasks_list error for key %s: %s", key, error)
            if self.metrics:
                self.metrics.record_error("set_tasks_list")

    async def invalidate(self, task_id: int | None = None) -> None:
        if not self.is_enabled or self._client is None:
            return
        try:
            keys_to_delete: list[str] = []
            if task_id is not None:
                keys_to_delete.append(f"task:{task_id}")

            cursor = 0
            while True:
                cursor, matched_keys = await self._client.scan(
                    cursor, match="tasks:list:*", count=50
                )
                keys_to_delete.extend(matched_keys)
                if cursor == 0:
                    break

            if keys_to_delete:
                await self._client.delete(*keys_to_delete)
        except (RedisError, OSError) as error:
            logger.warning("cache invalidate error: %s", error)
            if self.metrics:
                self.metrics.record_error("invalidate")
