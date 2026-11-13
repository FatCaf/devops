import psycopg
import pytest
from psycopg_pool import PoolTimeout

from tasks_api.database import run_with_retry
from tasks_api.main import create_app
from tasks_api.repository import DatabaseUnavailableError


class FlakyOperation:
    def __init__(self, failures: int, error: Exception) -> None:
        self.failures = failures
        self.error = error
        self.calls = 0

    async def __call__(self) -> str:
        self.calls += 1
        if self.calls <= self.failures:
            raise self.error
        return "rows"


async def test_read_is_retried_once_after_operational_error() -> None:
    operation = FlakyOperation(failures=1, error=psycopg.OperationalError("server closed"))

    result = await run_with_retry(operation, attempts=2)

    assert result == "rows"
    assert operation.calls == 2


async def test_persistent_failure_becomes_database_unavailable() -> None:
    operation = FlakyOperation(failures=5, error=psycopg.OperationalError("down"))

    with pytest.raises(DatabaseUnavailableError):
        await run_with_retry(operation, attempts=2)

    assert operation.calls == 2


async def test_write_on_read_only_replica_is_unavailable_not_retried() -> None:
    operation = FlakyOperation(failures=1, error=psycopg.errors.ReadOnlySqlTransaction())

    with pytest.raises(DatabaseUnavailableError):
        await run_with_retry(operation, attempts=1)

    assert operation.calls == 1


async def test_pool_timeout_is_not_retried() -> None:
    operation = FlakyOperation(failures=5, error=PoolTimeout("no connection"))

    with pytest.raises(DatabaseUnavailableError):
        await run_with_retry(operation, attempts=2)

    assert operation.calls == 1


async def test_programming_errors_are_not_masked_as_unavailable() -> None:
    operation = FlakyOperation(failures=1, error=psycopg.errors.UndefinedTable())

    with pytest.raises(psycopg.errors.UndefinedTable):
        await run_with_retry(operation, attempts=2)

    assert operation.calls == 1


async def test_startup_fails_fast_without_database_settings(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    for name in ("DB_RW_HOST", "DB_NAME", "DB_USER", "DB_PASSWORD"):
        monkeypatch.delenv(name, raising=False)
    app = create_app()

    with pytest.raises(RuntimeError, match="DB_RW_HOST"):
        async with app.router.lifespan_context(app):
            pass
