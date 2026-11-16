import json
import logging
from collections.abc import Callable, Sequence
from dataclasses import dataclass
from typing import Any

import redis.asyncio as redis
from pydantic import ValidationError
from redis.exceptions import RedisError

from tasks_api.config import RedisSettings
from tasks_api.metrics import CacheMetrics
from tasks_api.models import Task

logger = logging.getLogger("tasks_api.cache")

INITIAL_GENERATION = "0"
GENERATION_TTL_SECONDS = 86_400
KEY_PREFIX = "v2"
LIST_KEY_PATTERN = f"{KEY_PREFIX}:tasks:list:*"
LIST_GENERATION_KEY = f"{KEY_PREFIX}:generation:tasks:list"
TASK_ENDPOINT = "/tasks/{task_id}"
LIST_ENDPOINT = "/tasks"
CONNECTION_ERRORS = (RedisError, OSError)


class CacheUnavailableError(Exception):
    pass


class CorruptCacheEntryError(ValueError):
    pass


@dataclass(frozen=True)
class CacheLookup[T]:
    value: T | None
    generation: str


def task_key(task_id: int) -> str:
    return f"{KEY_PREFIX}:task:{task_id}"


def task_generation_key(task_id: int) -> str:
    return f"{KEY_PREFIX}:generation:task:{task_id}"


def list_key(limit: int, offset: int) -> str:
    return f"{KEY_PREFIX}:tasks:list:{limit}:{offset}"


def encode_entry(data: Any, generation: str) -> str:
    return json.dumps({"generation": generation, "data": data})


def decode_entry(raw: str) -> tuple[str, Any]:
    try:
        envelope = json.loads(raw)
    except json.JSONDecodeError as error:
        raise CorruptCacheEntryError("entry is not valid JSON") from error
    if not isinstance(envelope, dict) or "generation" not in envelope or "data" not in envelope:
        raise CorruptCacheEntryError("entry has no generation envelope")
    return str(envelope["generation"]), envelope["data"]


def decode_task(data: Any) -> Task:
    try:
        return Task.model_validate(data)
    except ValidationError as error:
        raise CorruptCacheEntryError("entry is not a task") from error


def decode_task_list(data: Any) -> list[Task]:
    if not isinstance(data, list):
        raise CorruptCacheEntryError("entry is not a task list")
    return [decode_task(item) for item in data]


class CacheService:
    def __init__(
        self,
        settings: RedisSettings,
        metrics: CacheMetrics | None = None,
        client: redis.Redis | None = None,
    ) -> None:
        self.settings = settings
        self.metrics = metrics
        self._client = client

    async def open(self) -> None:
        if not self.settings.enabled:
            logger.info("redis cache disabled")
            return
        if self._client is None:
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
        except CONNECTION_ERRORS as error:
            logger.warning(
                "could not connect to redis at startup: %s (will retry on requests)",
                type(error).__name__,
            )
            self._record_error("startup_ping")

    async def close(self) -> None:
        if self._client is not None:
            await self._client.aclose()
            self._client = None

    @property
    def is_enabled(self) -> bool:
        return self.settings.enabled and self._client is not None

    def _require_client(self) -> redis.Redis:
        if not self.is_enabled or self._client is None:
            raise CacheUnavailableError("cache is disabled or client not initialized")
        return self._client

    def _record_error(self, operation: str) -> None:
        if self.metrics:
            self.metrics.record_error(operation)

    def _record_lookup(self, endpoint: str, hit: bool) -> None:
        if not self.metrics:
            return
        if hit:
            self.metrics.record_hit(endpoint)
        else:
            self.metrics.record_miss(endpoint)

    async def _lookup[T](
        self,
        key: str,
        generation_key: str,
        endpoint: str,
        decode: Callable[[Any], T],
    ) -> CacheLookup[T]:
        client = self._require_client()
        try:
            raw, current = await client.mget(key, generation_key)
        except CONNECTION_ERRORS as error:
            logger.warning("cache read error for key %s: %s", key, type(error).__name__)
            self._record_error("get")
            raise CacheUnavailableError(type(error).__name__) from error
        generation = current or INITIAL_GENERATION
        value = await self._decode_fresh(client, key, raw, generation, decode)
        self._record_lookup(endpoint, hit=value is not None)
        return CacheLookup(value=value, generation=generation)

    async def _decode_fresh[T](
        self,
        client: redis.Redis,
        key: str,
        raw: str | None,
        generation: str,
        decode: Callable[[Any], T],
    ) -> T | None:
        if raw is None:
            return None
        try:
            stored_generation, data = decode_entry(raw)
            value = decode(data)
        except CorruptCacheEntryError as error:
            logger.warning("evicting corrupt cache entry %s: %s", key, error)
            self._record_error("decode")
            await self._evict(client, key)
            return None
        if stored_generation != generation:
            return None
        return value

    async def _evict(self, client: redis.Redis, key: str) -> None:
        try:
            await client.delete(key)
        except CONNECTION_ERRORS as error:
            logger.warning("cache evict error for key %s: %s", key, type(error).__name__)
            self._record_error("evict")

    async def _store(self, key: str, data: Any, generation: str) -> None:
        if not self.is_enabled or self._client is None:
            return
        try:
            await self._client.set(
                key, encode_entry(data, generation), ex=self.settings.ttl_seconds
            )
        except CONNECTION_ERRORS as error:
            logger.warning("cache write error for key %s: %s", key, type(error).__name__)
            self._record_error("set")

    async def get_task(self, task_id: int) -> CacheLookup[Task]:
        return await self._lookup(
            task_key(task_id), task_generation_key(task_id), TASK_ENDPOINT, decode_task
        )

    async def set_task(self, task: Task, generation: str) -> None:
        await self._store(task_key(task.id), task.model_dump(mode="json"), generation)

    async def get_tasks_list(self, limit: int, offset: int) -> CacheLookup[list[Task]]:
        return await self._lookup(
            list_key(limit, offset), LIST_GENERATION_KEY, LIST_ENDPOINT, decode_task_list
        )

    async def set_tasks_list(
        self, limit: int, offset: int, tasks: Sequence[Task], generation: str
    ) -> None:
        data = [task.model_dump(mode="json") for task in tasks]
        await self._store(list_key(limit, offset), data, generation)

    async def _bump_generation(self, client: redis.Redis, generation_key: str) -> None:
        await client.incr(generation_key)
        await client.expire(generation_key, GENERATION_TTL_SECONDS)

    async def _list_keys(self, client: redis.Redis) -> list[str]:
        keys: list[str] = []
        cursor = 0
        while True:
            cursor, matched = await client.scan(cursor, match=LIST_KEY_PATTERN, count=50)
            keys.extend(matched)
            if cursor == 0:
                return keys

    async def invalidate(self, task_id: int | None = None) -> None:
        if not self.is_enabled or self._client is None:
            return
        client = self._client
        try:
            keys_to_delete: list[str] = []
            if task_id is not None:
                await self._bump_generation(client, task_generation_key(task_id))
                keys_to_delete.append(task_key(task_id))
            await self._bump_generation(client, LIST_GENERATION_KEY)
            keys_to_delete.extend(await self._list_keys(client))
            if keys_to_delete:
                await client.delete(*keys_to_delete)
        except CONNECTION_ERRORS as error:
            logger.warning("cache invalidate error: %s", type(error).__name__)
            self._record_error("invalidate")
