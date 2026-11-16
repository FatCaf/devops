from sqlalchemy.engine import URL

from tasks_api.config import DatabaseSettings, MigrationSettings

MIGRATION_DRIVER = "postgresql+psycopg"


def build_migration_url(settings: DatabaseSettings) -> URL:
    query = {
        "sslmode": settings.sslmode,
        "connect_timeout": str(settings.connect_timeout),
        "application_name": settings.application_name,
        "target_session_attrs": "read-write",
    }
    if settings.sslrootcert:
        query["sslrootcert"] = settings.sslrootcert
    return URL.create(
        MIGRATION_DRIVER,
        username=settings.user.resolve(),
        password=settings.password.resolve(),
        host=settings.rw_host,
        port=settings.port,
        database=settings.name,
        query=query,
    )


def session_setup_statements(settings: MigrationSettings) -> list[str]:
    statements = [
        f"SET lock_timeout = {settings.lock_timeout_ms}",
        f"SET statement_timeout = {settings.statement_timeout_ms}",
    ]
    if settings.role:
        statements.append(f'SET ROLE "{settings.role}"')
    return statements
