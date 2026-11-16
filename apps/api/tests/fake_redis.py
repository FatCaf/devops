import fnmatch

from redis.exceptions import ConnectionError as RedisConnectionError


class FakeRedis:
    def __init__(self, failing: bool = False) -> None:
        self.storage: dict[str, str] = {}
        self.expirations: dict[str, int] = {}
        self.failing = failing

    def _ensure_available(self) -> None:
        if self.failing:
            raise RedisConnectionError("redis is down")

    async def ping(self) -> bool:
        self._ensure_available()
        return True

    async def get(self, key: str) -> str | None:
        self._ensure_available()
        return self.storage.get(key)

    async def mget(self, *keys: str) -> list[str | None]:
        self._ensure_available()
        return [self.storage.get(key) for key in keys]

    async def set(self, key: str, value: str, ex: int | None = None) -> bool:
        self._ensure_available()
        self.storage[key] = value
        if ex is not None:
            self.expirations[key] = ex
        return True

    async def delete(self, *keys: str) -> int:
        self._ensure_available()
        return sum(1 for key in keys if self.storage.pop(key, None) is not None)

    async def incr(self, key: str) -> int:
        self._ensure_available()
        value = int(self.storage.get(key, "0")) + 1
        self.storage[key] = str(value)
        return value

    async def expire(self, key: str, seconds: int) -> bool:
        self._ensure_available()
        self.expirations[key] = seconds
        return key in self.storage

    async def scan(self, cursor: int, match: str, count: int) -> tuple[int, list[str]]:
        self._ensure_available()
        return 0, [key for key in self.storage if fnmatch.fnmatchcase(key, match)]

    async def aclose(self) -> None:
        return None
