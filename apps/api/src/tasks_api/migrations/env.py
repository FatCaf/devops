import logging
import os

from alembic import context
from sqlalchemy import create_engine
from sqlalchemy.pool import NullPool

from tasks_api.config import load_log_level, load_migration_settings
from tasks_api.logging_setup import configure_logging
from tasks_api.migration_runtime import build_migration_url, session_setup_statements


def run_migrations_offline() -> None:
    context.configure(
        dialect_name="postgresql",
        literal_binds=True,
        transaction_per_migration=True,
    )
    with context.begin_transaction():
        context.run_migrations()


def run_migrations_online() -> None:
    settings = load_migration_settings(os.environ)
    engine = create_engine(build_migration_url(settings.database), poolclass=NullPool)
    try:
        with engine.connect() as connection:
            for statement in session_setup_statements(settings):
                connection.exec_driver_sql(statement)
            connection.commit()
            context.configure(connection=connection, transaction_per_migration=True)
            with context.begin_transaction():
                context.run_migrations()
    finally:
        engine.dispose()


if context.is_offline_mode():
    run_migrations_offline()
else:
    configure_logging(load_log_level(os.environ))
    logging.getLogger("alembic").setLevel(logging.INFO)
    run_migrations_online()
