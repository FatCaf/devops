import io
import os
from pathlib import Path

import pytest
from alembic import command
from alembic.config import Config
from alembic.script import ScriptDirectory
from sqlalchemy import create_engine
from sqlalchemy.pool import NullPool

from tasks_api.config import ConfigError, load_migration_settings
from tasks_api.migration_runtime import build_migration_url, session_setup_statements

ALEMBIC_INI = Path(__file__).resolve().parents[1] / "alembic.ini"

BASE_ENV = {
    "DB_RW_HOST": "pg-rw.database.svc",
    "DB_RO_HOST": "pg-ro.database.svc",
    "DB_NAME": "tasks_db",
    "DB_USER": "v-k8s-tasks-migrator@x",
    "DB_PASSWORD": "p@ss:w/rd%?#",
}


MIGRATION_DATABASE_ENV = ("DB_RW_HOST", "DB_NAME", "DB_MIGRATION_ROLE")
MIGRATION_CREDENTIAL_ENV = (("DB_USER", "DB_USER_FILE"), ("DB_PASSWORD", "DB_PASSWORD_FILE"))


def migration_database_configured() -> bool:
    has_required = all(os.environ.get(name) for name in MIGRATION_DATABASE_ENV)
    has_credentials = all(
        os.environ.get(value) or os.environ.get(file) for value, file in MIGRATION_CREDENTIAL_ENV
    )
    return has_required and has_credentials


def alembic_config(output: io.StringIO | None = None) -> Config:
    return Config(str(ALEMBIC_INI), output_buffer=output or io.StringIO(), stdout=io.StringIO())


def test_migration_url_targets_primary_with_raw_credentials() -> None:
    url = build_migration_url(load_migration_settings(BASE_ENV).database)

    assert url.drivername == "postgresql+psycopg"
    assert url.host == "pg-rw.database.svc"
    assert url.port == 5432
    assert url.database == "tasks_db"
    assert url.username == "v-k8s-tasks-migrator@x"
    assert url.password == "p@ss:w/rd%?#"
    assert url.query["target_session_attrs"] == "read-write"
    assert url.query["application_name"] == "tasks-api-migrate"


def test_migration_url_renders_url_encoded_credentials() -> None:
    url = build_migration_url(load_migration_settings(BASE_ENV).database)

    rendered = url.render_as_string(hide_password=False)

    assert "v-k8s-tasks-migrator%40x:p%40ss%3Aw%2Frd%25%3F%23@pg-rw.database.svc" in rendered


def test_migration_url_passes_tls_settings() -> None:
    env = BASE_ENV | {"DB_SSLMODE": "verify-full", "DB_SSLROOTCERT": "/etc/pg/ca.crt"}

    url = build_migration_url(load_migration_settings(env).database)

    assert url.query["sslmode"] == "verify-full"
    assert url.query["sslrootcert"] == "/etc/pg/ca.crt"


def test_migration_credentials_are_read_from_files(tmp_path: Path) -> None:
    user_file = tmp_path / "db-username"
    password_file = tmp_path / "db-password"
    user_file.write_text("migrator\n")
    password_file.write_text("from-file\n")
    env = {
        "DB_RW_HOST": "pg-rw",
        "DB_NAME": "tasks_db",
        "DB_USER_FILE": str(user_file),
        "DB_PASSWORD_FILE": str(password_file),
    }

    url = build_migration_url(load_migration_settings(env).database)

    assert (url.username, url.password) == ("migrator", "from-file")


def test_session_setup_without_role_only_sets_timeouts() -> None:
    settings = load_migration_settings(BASE_ENV)

    assert session_setup_statements(settings) == [
        "SET lock_timeout = 5000",
        "SET statement_timeout = 300000",
    ]


def test_session_setup_switches_to_owner_role_and_custom_timeouts() -> None:
    env = BASE_ENV | {
        "DB_MIGRATION_ROLE": "tasks_app",
        "DB_MIGRATION_LOCK_TIMEOUT_MS": "2000",
        "DB_MIGRATION_STATEMENT_TIMEOUT_MS": "60000",
    }

    statements = session_setup_statements(load_migration_settings(env))

    assert statements == [
        "SET lock_timeout = 2000",
        "SET statement_timeout = 60000",
        'SET ROLE "tasks_app"',
    ]


@pytest.mark.parametrize("role", ['tasks_app"; DROP TABLE tasks; --', "Tasks", "1role", "a b"])
def test_unsafe_migration_role_is_rejected(role: str) -> None:
    with pytest.raises(ConfigError, match="DB_MIGRATION_ROLE"):
        load_migration_settings(BASE_ENV | {"DB_MIGRATION_ROLE": role})


def test_negative_migration_timeout_is_rejected() -> None:
    with pytest.raises(ConfigError, match="DB_MIGRATION_LOCK_TIMEOUT_MS"):
        load_migration_settings(BASE_ENV | {"DB_MIGRATION_LOCK_TIMEOUT_MS": "-1"})


def test_revision_history_is_linear_from_baseline() -> None:
    script = ScriptDirectory.from_config(alembic_config())

    revisions = [revision.revision for revision in script.walk_revisions("base", "heads")]

    assert script.get_heads() == ["0002"]
    assert revisions == ["0002", "0001"]
    assert script.get_revision("0001").down_revision is None


def test_offline_upgrade_renders_idempotent_baseline_and_online_safe_check() -> None:
    output = io.StringIO()

    command.upgrade(alembic_config(output), "head", sql=True)

    sql = output.getvalue()
    assert "CREATE TABLE IF NOT EXISTS tasks" in sql
    assert "GRANT SELECT, INSERT, UPDATE, DELETE ON TABLE tasks TO tasks_rw" in sql
    assert "REVOKE ALL ON TABLE alembic_version FROM tasks_rw" in sql
    assert "NOT VALID" in sql
    assert sql.index("NOT VALID") < sql.index("VALIDATE CONSTRAINT tasks_status_check")
    assert "COMMIT" in sql[sql.index("NOT VALID") : sql.index("VALIDATE CONSTRAINT")]


def test_offline_downgrade_drops_check_constraint() -> None:
    output = io.StringIO()

    command.downgrade(alembic_config(output), "0002:0001", sql=True)

    assert "DROP CONSTRAINT IF EXISTS tasks_status_check" in output.getvalue()


@pytest.mark.integration
@pytest.mark.skipif(
    not migration_database_configured(),
    reason="PostgreSQL env (DB_*) with DB_MIGRATION_ROLE is not set",
)
def test_upgrade_head_against_real_database() -> None:
    command.upgrade(alembic_config(), "head")

    settings = load_migration_settings(os.environ)
    engine = create_engine(build_migration_url(settings.database), poolclass=NullPool)
    try:
        with engine.connect() as connection:
            version = connection.exec_driver_sql("SELECT version_num FROM alembic_version")
            validated = connection.exec_driver_sql(
                "SELECT convalidated FROM pg_constraint WHERE conname = 'tasks_status_check'"
            )
            assert version.scalar_one() == "0002"
            assert validated.scalar_one() is True
    finally:
        engine.dispose()
