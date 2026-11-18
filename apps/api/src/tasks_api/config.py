import re
from collections.abc import Mapping
from dataclasses import dataclass
from pathlib import Path
from urllib.parse import quote

MIGRATION_ROLE_PATTERN = re.compile(r"[a-z_][a-z0-9_]{0,62}")


class ConfigError(RuntimeError):
    pass


@dataclass(frozen=True)
class Credential:
    env_name: str
    value: str | None
    file_path: Path | None

    @classmethod
    def from_env(cls, env: Mapping[str, str], env_name: str) -> "Credential":
        file_value = env.get(f"{env_name}_FILE")
        return cls(
            env_name=env_name,
            value=env.get(env_name) or None,
            file_path=Path(file_value) if file_value else None,
        )

    def resolve(self) -> str:
        if self.file_path is not None:
            return self._read_file(self.file_path)
        if self.value:
            return self.value
        raise ConfigError(f"{self.env_name} or {self.env_name}_FILE must be set")

    def _read_file(self, path: Path) -> str:
        try:
            content = path.read_text(encoding="utf-8").strip()
        except OSError as error:
            raise ConfigError(f"cannot read {self.env_name}_FILE at {path}") from error
        if not content:
            raise ConfigError(f"{self.env_name}_FILE at {path} is empty")
        return content


@dataclass(frozen=True)
class PoolSettings:
    min_size: int
    max_size: int
    acquire_timeout: float
    max_idle: float
    max_lifetime: float
    reconnect_timeout: float


@dataclass(frozen=True)
class RedisSettings:
    host: str
    port: int
    password: Credential | None
    ttl_seconds: int
    timeout: float
    enabled: bool


@dataclass(frozen=True)
class RabbitMQSettings:
    host: str
    port: int
    user: Credential
    password: Credential
    queue_name: str
    timeout: float
    delivery_limit: int
    reconnect_backoff: float
    enabled: bool

    @property
    def dead_letter_exchange(self) -> str:
        return f"{self.queue_name}.dlx"

    @property
    def dead_letter_queue(self) -> str:
        return f"{self.queue_name}.dlq"

    def get_url(self) -> str:
        user = quote(self.user.resolve(), safe="")
        password = quote(self.password.resolve(), safe="")
        return f"amqp://{user}:{password}@{self.host}:{self.port}/"


DEFAULT_MAX_RETRY_ATTEMPTS = 30
MIN_RETRY_ATTEMPTS = 2


@dataclass(frozen=True)
class WorkerSettings:
    work_seconds: float
    retry_delay_seconds: float
    shutdown_timeout_seconds: float
    sweep_interval_seconds: float
    stale_pending_seconds: float
    sweep_batch_size: int
    max_retry_attempts: int


@dataclass(frozen=True)
class DatabaseSettings:
    rw_host: str
    ro_host: str
    port: int
    name: str
    user: Credential
    password: Credential
    sslmode: str
    sslrootcert: str | None
    connect_timeout: int
    ready_timeout: float
    application_name: str
    pool: PoolSettings


@dataclass(frozen=True)
class MigrationSettings:
    database: DatabaseSettings
    role: str | None
    lock_timeout_ms: int
    statement_timeout_ms: int


def _required(env: Mapping[str, str], name: str) -> str:
    value = env.get(name, "").strip()
    if not value:
        raise ConfigError(f"{name} must be set")
    return value


def _number[T: (int, float)](env: Mapping[str, str], name: str, default: T, kind: type[T]) -> T:
    raw = env.get(name, "").strip()
    if not raw:
        return default
    try:
        parsed = kind(raw)
    except ValueError as error:
        raise ConfigError(f"{name} must be a {kind.__name__}, got {raw!r}") from error
    if parsed < 0:
        raise ConfigError(f"{name} must not be negative")
    return parsed


def load_pool_settings(env: Mapping[str, str]) -> PoolSettings:
    min_size = _number(env, "DB_POOL_MIN_SIZE", 1, int)
    max_size = _number(env, "DB_POOL_MAX_SIZE", 5, int)
    if max_size < max(min_size, 1):
        raise ConfigError("DB_POOL_MAX_SIZE must be >= DB_POOL_MIN_SIZE and >= 1")
    return PoolSettings(
        min_size=min_size,
        max_size=max_size,
        acquire_timeout=_number(env, "DB_POOL_TIMEOUT", 3.0, float),
        max_idle=_number(env, "DB_POOL_MAX_IDLE", 300.0, float),
        max_lifetime=_number(env, "DB_POOL_MAX_LIFETIME", 1800.0, float),
        reconnect_timeout=_number(env, "DB_POOL_RECONNECT_TIMEOUT", 300.0, float),
    )


def load_database_settings(env: Mapping[str, str]) -> DatabaseSettings:
    rw_host = _required(env, "DB_RW_HOST")
    user = Credential.from_env(env, "DB_USER")
    password = Credential.from_env(env, "DB_PASSWORD")
    user.resolve()
    password.resolve()
    return DatabaseSettings(
        rw_host=rw_host,
        ro_host=env.get("DB_RO_HOST", "").strip() or rw_host,
        port=_number(env, "DB_PORT", 5432, int),
        name=_required(env, "DB_NAME"),
        user=user,
        password=password,
        sslmode=env.get("DB_SSLMODE", "").strip() or "prefer",
        sslrootcert=env.get("DB_SSLROOTCERT", "").strip() or None,
        connect_timeout=_number(env, "DB_CONNECT_TIMEOUT", 3, int),
        ready_timeout=_number(env, "DB_READY_TIMEOUT", 2.0, float),
        application_name=env.get("DB_APPLICATION_NAME", "").strip() or "tasks-api",
        pool=load_pool_settings(env),
    )


def load_migration_role(env: Mapping[str, str]) -> str | None:
    role = env.get("DB_MIGRATION_ROLE", "").strip()
    if not role:
        return None
    if not MIGRATION_ROLE_PATTERN.fullmatch(role):
        raise ConfigError("DB_MIGRATION_ROLE must be a lowercase PostgreSQL identifier")
    return role


def load_migration_settings(env: Mapping[str, str]) -> MigrationSettings:
    database_env = {"DB_APPLICATION_NAME": "tasks-api-migrate"} | dict(env)
    return MigrationSettings(
        database=load_database_settings(database_env),
        role=load_migration_role(env),
        lock_timeout_ms=_number(env, "DB_MIGRATION_LOCK_TIMEOUT_MS", 5000, int),
        statement_timeout_ms=_number(env, "DB_MIGRATION_STATEMENT_TIMEOUT_MS", 300000, int),
    )


def load_redis_settings(env: Mapping[str, str]) -> RedisSettings:
    host = env.get("REDIS_HOST", "").strip()
    password_val = env.get("REDIS_PASSWORD") or env.get("REDIS_PASSWORD_FILE")
    password = Credential.from_env(env, "REDIS_PASSWORD") if password_val else None
    if password is not None:
        password.resolve()
    return RedisSettings(
        host=host,
        port=_number(env, "REDIS_PORT", 6379, int),
        password=password,
        ttl_seconds=_number(env, "REDIS_CACHE_TTL", 60, int),
        timeout=_number(env, "REDIS_TIMEOUT", 0.5, float),
        enabled=bool(host),
    )


def load_rabbitmq_settings(env: Mapping[str, str]) -> RabbitMQSettings:
    host = env.get("RABBITMQ_HOST", "").strip()
    user = Credential.from_env(env, "RABBITMQ_USER")
    password = Credential.from_env(env, "RABBITMQ_PASSWORD")
    enabled = bool(host)
    if enabled:
        user.resolve()
        password.resolve()
    return RabbitMQSettings(
        host=host,
        port=_number(env, "RABBITMQ_PORT", 5672, int),
        user=user,
        password=password,
        queue_name=env.get("RABBITMQ_QUEUE", "").strip() or "tasks.work",
        timeout=_number(env, "RABBITMQ_TIMEOUT", 5.0, float),
        delivery_limit=_number(env, "RABBITMQ_DELIVERY_LIMIT", 5, int),
        reconnect_backoff=_number(env, "RABBITMQ_RECONNECT_BACKOFF", 10.0, float),
        enabled=enabled,
    )


def load_worker_settings(env: Mapping[str, str]) -> WorkerSettings:
    max_retry_attempts = _number(env, "WORKER_MAX_RETRY_ATTEMPTS", DEFAULT_MAX_RETRY_ATTEMPTS, int)
    if max_retry_attempts < MIN_RETRY_ATTEMPTS:
        raise ConfigError(f"WORKER_MAX_RETRY_ATTEMPTS must be >= {MIN_RETRY_ATTEMPTS}")
    return WorkerSettings(
        work_seconds=_number(env, "WORKER_WORK_SECONDS", 1.0, float),
        retry_delay_seconds=_number(env, "WORKER_RETRY_DELAY_SECONDS", 2.0, float),
        shutdown_timeout_seconds=_number(env, "WORKER_SHUTDOWN_TIMEOUT_SECONDS", 20.0, float),
        sweep_interval_seconds=_number(env, "WORKER_SWEEP_INTERVAL_SECONDS", 60.0, float),
        stale_pending_seconds=_number(env, "WORKER_STALE_PENDING_SECONDS", 120.0, float),
        sweep_batch_size=_number(env, "WORKER_SWEEP_BATCH_SIZE", 100, int),
        max_retry_attempts=max_retry_attempts,
    )


def load_log_level(env: Mapping[str, str]) -> str:
    return env.get("LOG_LEVEL", "").strip().upper() or "INFO"
