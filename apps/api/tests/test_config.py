from pathlib import Path

import pytest

from tasks_api.config import (
    DEFAULT_MAX_RETRY_ATTEMPTS,
    ConfigError,
    Credential,
    load_database_settings,
    load_log_level,
    load_rabbitmq_settings,
    load_worker_settings,
)
from tasks_api.database import build_conninfo, credentials_provider
from tasks_api.worker import TaskProcessor

BASE_ENV = {
    "DB_RW_HOST": "pg-rw.database.svc",
    "DB_NAME": "tasks_db",
    "DB_USER": "tasks_app",
    "DB_PASSWORD": "env-secret",
}


def test_read_host_defaults_to_write_host() -> None:
    settings = load_database_settings(BASE_ENV)

    assert settings.ro_host == "pg-rw.database.svc"
    assert settings.port == 5432
    assert settings.pool.max_size == 5


def test_read_host_and_pool_overrides() -> None:
    env = BASE_ENV | {"DB_RO_HOST": "pg-ro", "DB_PORT": "6432", "DB_POOL_MAX_SIZE": "10"}

    settings = load_database_settings(env)

    assert settings.ro_host == "pg-ro"
    assert settings.port == 6432
    assert settings.pool.max_size == 10


@pytest.mark.parametrize("missing", ["DB_RW_HOST", "DB_NAME", "DB_USER", "DB_PASSWORD"])
def test_missing_required_setting_fails_fast(missing: str) -> None:
    env = {key: value for key, value in BASE_ENV.items() if key != missing}

    with pytest.raises(ConfigError, match=missing):
        load_database_settings(env)


@pytest.mark.parametrize(
    ("name", "value"), [("DB_PORT", "abc"), ("DB_POOL_TIMEOUT", "-1"), ("DB_POOL_MAX_SIZE", "0")]
)
def test_invalid_numbers_are_rejected(name: str, value: str) -> None:
    with pytest.raises(ConfigError, match=name):
        load_database_settings(BASE_ENV | {name: value})


def test_password_file_wins_and_is_reread(tmp_path: Path) -> None:
    secret_file = tmp_path / "password"
    secret_file.write_text("from-file-v1\n")
    credential = Credential.from_env(
        {"DB_PASSWORD": "env-secret", "DB_PASSWORD_FILE": str(secret_file)}, "DB_PASSWORD"
    )

    first = credential.resolve()
    secret_file.write_text("from-file-v2")
    second = credential.resolve()

    assert (first, second) == ("from-file-v1", "from-file-v2")


def test_unreadable_secret_file_error_does_not_leak_content(tmp_path: Path) -> None:
    credential = Credential.from_env({"DB_USER_FILE": str(tmp_path / "absent")}, "DB_USER")

    with pytest.raises(ConfigError, match="cannot read DB_USER_FILE"):
        credential.resolve()


def test_empty_secret_file_is_rejected(tmp_path: Path) -> None:
    secret_file = tmp_path / "user"
    secret_file.write_text("  \n")
    credential = Credential.from_env({"DB_USER_FILE": str(secret_file)}, "DB_USER")

    with pytest.raises(ConfigError, match="empty"):
        credential.resolve()


def test_conninfo_never_contains_credentials() -> None:
    settings = load_database_settings(BASE_ENV)

    conninfo = build_conninfo(settings, settings.rw_host, "read-write")

    assert "env-secret" not in conninfo
    assert "tasks_app" not in conninfo
    assert "target_session_attrs=read-write" in conninfo
    assert "connect_timeout=3" in conninfo


def test_credentials_provider_reads_rotated_secret(tmp_path: Path) -> None:
    secret_file = tmp_path / "password"
    secret_file.write_text("old")
    settings = load_database_settings(BASE_ENV | {"DB_PASSWORD_FILE": str(secret_file)})
    provider = credentials_provider(settings)

    before = provider()["password"]
    secret_file.write_text("rotated")
    after = provider()["password"]

    assert (before, after) == ("old", "rotated")


def test_log_level_defaults_to_info() -> None:
    assert load_log_level({}) == "INFO"
    assert load_log_level({"LOG_LEVEL": "debug"}) == "DEBUG"


def test_rabbitmq_url_encodes_credentials() -> None:
    settings = load_rabbitmq_settings(
        {"RABBITMQ_HOST": "mq", "RABBITMQ_USER": "app@x", "RABBITMQ_PASSWORD": "p@ss/w:rd#?%"}
    )

    assert settings.get_url() == "amqp://app%40x:p%40ss%2Fw%3Ard%23%3F%25@mq:5672/"


def test_rabbitmq_defaults_use_dedicated_work_queue() -> None:
    settings = load_rabbitmq_settings({})

    assert settings.enabled is False
    assert settings.queue_name == "tasks.work"
    assert settings.delivery_limit == 5


def test_worker_settings_defaults_and_overrides() -> None:
    defaults = load_worker_settings({})
    custom = load_worker_settings({"WORKER_STALE_PENDING_SECONDS": "30"})

    assert defaults.shutdown_timeout_seconds < 30
    assert defaults.stale_pending_seconds == 120
    assert custom.stale_pending_seconds == 30
    assert defaults.max_retry_attempts == 30


@pytest.mark.parametrize("attempts", ["0", "1"])
def test_worker_settings_reject_retry_budget_without_a_retry(attempts: str) -> None:
    with pytest.raises(ConfigError, match="WORKER_MAX_RETRY_ATTEMPTS"):
        load_worker_settings({"WORKER_MAX_RETRY_ATTEMPTS": attempts})


def test_worker_settings_accept_smallest_retry_budget() -> None:
    settings = load_worker_settings({"WORKER_MAX_RETRY_ATTEMPTS": "2"})

    assert settings.max_retry_attempts == 2


def test_worker_retry_default_has_single_source() -> None:
    assert load_worker_settings({}).max_retry_attempts == DEFAULT_MAX_RETRY_ATTEMPTS
    assert TaskProcessor.__init__.__defaults__ == (DEFAULT_MAX_RETRY_ATTEMPTS,)
