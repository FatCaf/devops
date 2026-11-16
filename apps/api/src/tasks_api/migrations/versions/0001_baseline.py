from collections.abc import Sequence

from alembic import op

revision: str = "0001"
down_revision: str | Sequence[str] | None = None
branch_labels: str | Sequence[str] | None = None
depends_on: str | Sequence[str] | None = None


def upgrade() -> None:
    op.execute(
        """
        CREATE TABLE IF NOT EXISTS tasks (
            id bigserial PRIMARY KEY,
            title text NOT NULL,
            status text NOT NULL DEFAULT 'pending',
            created_at timestamptz NOT NULL DEFAULT now()
        )
        """
    )
    op.execute("GRANT SELECT, INSERT, UPDATE, DELETE ON TABLE tasks TO tasks_rw")
    op.execute("GRANT USAGE ON SEQUENCE tasks_id_seq TO tasks_rw")
    op.execute("REVOKE ALL ON TABLE alembic_version FROM tasks_rw")


def downgrade() -> None:
    op.execute("DROP TABLE IF EXISTS tasks")
