import asyncio
import logging
from collections.abc import AsyncIterator, Awaitable, Callable, Sequence
from contextlib import asynccontextmanager
from typing import Any

import psycopg
from psycopg import AsyncCursor
from psycopg.conninfo import make_conninfo
from psycopg.rows import class_row
from psycopg_pool import AsyncConnectionPool, PoolTimeout

from tasks_api.config import DatabaseSettings
from tasks_api.models import Task
from tasks_api.repository import DatabaseUnavailableError, ReadSource

logger = logging.getLogger(__name__)

UNAVAILABLE_ERRORS: tuple[type[Exception], ...] = (
    psycopg.OperationalError,
    psycopg.errors.ReadOnlySqlTransaction,
)

LIST_TASKS_SQL = (
    "SELECT id, title, status, created_at FROM tasks ORDER BY id DESC LIMIT %s OFFSET %s"
)
GET_TASK_SQL = "SELECT id, title, status, created_at FROM tasks WHERE id = %s"
CREATE_TASK_SQL = (
    "INSERT INTO tasks (title, status) VALUES (%s, 'pending') "
    "RETURNING id, title, status, created_at"
)
TRANSITION_TASK_STATUS_SQL = (
    "UPDATE tasks SET status = %s WHERE id = %s AND status = ANY(%s) "
    "RETURNING id, title, status, created_at"
)
STALE_PENDING_TASK_IDS_SQL = (
    "SELECT id FROM tasks WHERE status = 'pending' "
    "AND created_at < now() - make_interval(secs => %s) ORDER BY id LIMIT %s"
)
DELETE_TASK_SQL = "DELETE FROM tasks WHERE id = %s"


def build_conninfo(settings: DatabaseSettings, host: str, target_session_attrs: str) -> str:
    options: dict[str, Any] = {
        "host": host,
        "port": settings.port,
        "dbname": settings.name,
        "sslmode": settings.sslmode,
        "connect_timeout": settings.connect_timeout,
        "application_name": settings.application_name,
        "target_session_attrs": target_session_attrs,
    }
    if settings.sslrootcert:
        options["sslrootcert"] = settings.sslrootcert
    return make_conninfo(**options)


def credentials_provider(settings: DatabaseSettings) -> Callable[[], dict[str, Any]]:
    def resolve_credentials() -> dict[str, Any]:
        return {
            "user": settings.user.resolve(),
            "password": settings.password.resolve(),
            "autocommit": True,
        }

    return resolve_credentials


def create_pool(
    settings: DatabaseSettings, name: str, host: str, target_session_attrs: str
) -> AsyncConnectionPool:
    pool_settings = settings.pool
    return AsyncConnectionPool(
        conninfo=build_conninfo(settings, host, target_session_attrs),
        kwargs=credentials_provider(settings),
        name=name,
        min_size=pool_settings.min_size,
        max_size=pool_settings.max_size,
        timeout=pool_settings.acquire_timeout,
        max_idle=pool_settings.max_idle,
        max_lifetime=pool_settings.max_lifetime,
        reconnect_timeout=pool_settings.reconnect_timeout,
        check=AsyncConnectionPool.check_connection,
        open=False,
    )


class Database:
    def __init__(self, settings: DatabaseSettings) -> None:
        self.settings = settings
        self.write_pool = create_pool(settings, "write", settings.rw_host, "read-write")
        self.read_pool = create_pool(settings, "read", settings.ro_host, "any")

    @property
    def pools(self) -> tuple[AsyncConnectionPool, AsyncConnectionPool]:
        return self.write_pool, self.read_pool

    async def open(self) -> None:
        for pool in self.pools:
            await pool.open(wait=False)
        logger.info(
            "database pools opened",
            extra={"rw_host": self.settings.rw_host, "ro_host": self.settings.ro_host},
        )

    async def close(self) -> None:
        for pool in self.pools:
            await pool.close(timeout=5.0)
        logger.info("database pools closed")

    def pool_for(self, source: ReadSource) -> AsyncConnectionPool:
        if source is ReadSource.PRIMARY:
            return self.write_pool
        return self.read_pool

    async def is_ready(self) -> bool:
        try:
            async with asyncio.timeout(self.settings.ready_timeout):
                async with self.write_pool.connection(
                    timeout=self.settings.ready_timeout
                ) as connection:
                    await connection.execute("SELECT 1")
        except (TimeoutError, psycopg.Error) as error:
            logger.warning("readiness check failed", extra={"error": type(error).__name__})
            return False
        return True


@asynccontextmanager
async def task_cursor(pool: AsyncConnectionPool) -> AsyncIterator[AsyncCursor[Task]]:
    async with (
        pool.connection() as connection,
        connection.cursor(row_factory=class_row(Task)) as cursor,
    ):
        yield cursor


async def run_with_retry[T](operation: Callable[[], Awaitable[T]], attempts: int) -> T:
    for attempt in range(1, attempts + 1):
        try:
            return await operation()
        except PoolTimeout as error:
            logger.warning("no database connection available", extra={"attempt": attempt})
            raise DatabaseUnavailableError(type(error).__name__) from error
        except UNAVAILABLE_ERRORS as error:
            logger.warning(
                "database operation failed",
                extra={"error": type(error).__name__, "attempt": attempt},
            )
            if attempt == attempts:
                raise DatabaseUnavailableError(type(error).__name__) from error
    raise DatabaseUnavailableError("no attempts made")


class PostgresTaskRepository:
    read_attempts = 2
    write_attempts = 1

    def __init__(self, database: Database) -> None:
        self.database = database

    async def list_tasks(self, limit: int, offset: int, source: ReadSource) -> list[Task]:
        async def fetch() -> list[Task]:
            async with task_cursor(self.database.pool_for(source)) as cursor:
                await cursor.execute(LIST_TASKS_SQL, (limit, offset))
                return await cursor.fetchall()

        return await run_with_retry(fetch, self.read_attempts)

    async def get_task(self, task_id: int, source: ReadSource) -> Task | None:
        async def fetch() -> Task | None:
            async with task_cursor(self.database.pool_for(source)) as cursor:
                await cursor.execute(GET_TASK_SQL, (task_id,))
                return await cursor.fetchone()

        return await run_with_retry(fetch, self.read_attempts)

    async def create_task(self, title: str) -> Task:
        async def insert() -> Task:
            async with task_cursor(self.database.write_pool) as cursor:
                await cursor.execute(CREATE_TASK_SQL, (title,))
                created = await cursor.fetchone()
                if created is None:
                    raise DatabaseUnavailableError("insert returned no row")
                return created

        return await run_with_retry(insert, self.write_attempts)

    async def transition_task_status(
        self, task_id: int, from_statuses: Sequence[str], to_status: str
    ) -> Task | None:
        async def update() -> Task | None:
            async with task_cursor(self.database.write_pool) as cursor:
                await cursor.execute(
                    TRANSITION_TASK_STATUS_SQL, (to_status, task_id, list(from_statuses))
                )
                return await cursor.fetchone()

        return await run_with_retry(update, self.write_attempts)

    async def list_stale_pending_task_ids(self, older_than_seconds: float, limit: int) -> list[int]:
        async def fetch() -> list[int]:
            async with self.database.write_pool.connection() as connection:
                cursor = await connection.execute(
                    STALE_PENDING_TASK_IDS_SQL, (older_than_seconds, limit)
                )
                return [row[0] for row in await cursor.fetchall()]

        return await run_with_retry(fetch, self.read_attempts)

    async def delete_task(self, task_id: int) -> bool:
        async def delete() -> bool:
            async with self.database.write_pool.connection() as connection:
                result = await connection.execute(DELETE_TASK_SQL, (task_id,))
                return result.rowcount > 0

        return await run_with_retry(delete, self.write_attempts)
